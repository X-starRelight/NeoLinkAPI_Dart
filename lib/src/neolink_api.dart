import 'dart:async';
import 'dart:io';

import 'check_alive.dart';
import 'debugger.dart';
import 'exceptions.dart';
import 'neolink_cfg.dart';
import 'neolink_protocol_support.dart';
import 'neolink_state.dart';
import 'proxy_operator.dart';
import 'raw_connection.dart';
import 'secure_socket.dart';
import 'tcp_transformer.dart';
import 'transformer_types.dart';
import 'udp_transformer.dart';

/// Callback for runtime errors surfaced to the host application.
typedef ErrorEventHandler = void Function(String message, Object? cause);

/// Callback for plain-text server messages.
typedef ServerMessageHandler = void Function(String message);

/// Callback for lifecycle state transitions.
typedef StateChangedHandler = void Function(NeoLinkState state);

/// Decides whether to ask the server for an update URL after an unsupported
/// version handshake response.
typedef UnsupportedVersionDecision = bool Function(String serverResponse);

const String _unknownHost = 'unknown';
const int _defaultConnectTimeoutMillis = 1000;
const int _updateUrlTimeoutMillis = 15000;
const int _protocolSwitchGraceMillis = 3000;

class _TunAddrSlot {
  final Completer<Object?> completer = Completer<Object?>();
  bool cancelled = false;
}

final Object _tunAddrCancelled = Object();

class _Lifecycle {
  final int generation;
  final Completer<void> startup = Completer<void>();
  final Completer<void> supervisorDone = Completer<void>();
  final Completer<void> cleanup = Completer<void>();
  final Completer<void> closeSignal = Completer<void>();
  final Set<Object> activeConnections = <Object>{};
  final Set<Future<void>> workers = <Future<void>>{};
  CheckAliveThread? checkAliveThread;
  bool running = false;
  bool closeRequested = false;
  Object? startupError;
  Object? supervisorError;

  _Lifecycle(this.generation) {
    startup.future.catchError((_) {});
    supervisorDone.future.catchError((_) {});
    cleanup.future.catchError((_) {});
    closeSignal.future.catchError((_) {});
  }
}

class _ProtocolFlags {
  final bool tcpEnabled;
  final bool udpEnabled;

  const _ProtocolFlags(this.tcpEnabled, this.udpEnabled);

  factory _ProtocolFlags.fromCfg(NeoLinkCfg cfg) => _ProtocolFlags(cfg.tcpEnabled, cfg.udpEnabled);

  bool enabled(TransportProtocol protocol) => protocol == TransportProtocol.tcp ? tcpEnabled : udpEnabled;

  String asProtocolFlags() => '${tcpEnabled ? 'T' : ''}${udpEnabled ? 'U' : ''}';

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is _ProtocolFlags && other.tcpEnabled == tcpEnabled && other.udpEnabled == udpEnabled);

  @override
  int get hashCode => Object.hash(tcpEnabled, udpEnabled);
}

class _ProtocolSwitch {
  final _ProtocolFlags previous;
  final _ProtocolFlags requested;
  final int expiresAtMillis;

  const _ProtocolSwitch(this.previous, this.requested, this.expiresAtMillis);

  bool accepts(TransportProtocol protocol) => previous.enabled(protocol) || requested.enabled(protocol);

  bool isExpired(int nowMillis) => nowMillis >= expiresAtMillis;
}

/// Dart port of NeoLinkAPI 7.2.4: manages the control tunnel, heartbeat,
/// server command listener and TCP/UDP forwarding connections.
class NeoLinkAPI {
  static const String _version = '7.2.4';

  final NeoLinkCfg _cfg;
  int _lifecycleGeneration = 0;
  _Lifecycle? _lifecycle;
  NeoLinkCfg? _runtimeCfg;
  ProxyOperator? _proxyOperator;
  SecureSocket? _hookSocket;
  String? _updateUrl;
  String? _tunAddr;
  _TunAddrSlot _tunAddrSlot = _TunAddrSlot();
  int _lastReceivedTime = DateTime.now().millisecondsSinceEpoch;
  int _runtimeConnectToNpsTimeoutMillis = _defaultConnectTimeoutMillis;
  NeoLinkState _state = NeoLinkState.stopped;
  _ProtocolFlags? _pendingProtocolSwitchRollback;
  _ProtocolSwitch? _pendingProtocolSwitch;
  String? _lastServerTerminalMessage;

  /// Lifecycle state transition callback (null is treated as a no-op).
  StateChangedHandler? onStateChanged;

  /// Runtime error callback (null is treated as a no-op).
  ErrorEventHandler? onError;

  /// Plain server message callback (null is treated as a no-op).
  ServerMessageHandler? onServerMessage;

  /// Callback fired when a forwarded connection is established.
  ConnectionEventHandler? onConnect;

  /// Callback fired when a forwarded connection closes.
  ConnectionEventHandler? onDisconnect;

  /// Callback fired when business payload bytes are forwarded.
  TrafficEventHandler? onTraffic;

  /// Callback fired when connecting to NeoProxyServer's transfer port fails.
  void Function()? onConnectNeoFailure;

  /// Callback fired when connecting to the local downstream service fails.
  void Function()? onConnectLocalFailure;

  /// Decision hook for unsupported-version update URL negotiation.
  UnsupportedVersionDecision? unsupportedVersionDecision;

  /// Instance-level debug sink. When null, [Debugger.emit] is used.
  TransformerDebugSink? debugSink;

  NeoLinkAPI(this._cfg);

  /// Returns the API package version.
  static String version() => _version;

  /// Parses a server tunnel-address message, returning `null` when absent.
  static String? parseTunAddrMessage(String message) => NeoLinkProtocolSupport.parseTunAddrMessage(message);

  /// Whether the tunnel control loop is currently active.
  bool get isActive => _lifecycle?.running ?? false;

  /// The current lifecycle state.
  NeoLinkState get state => _state;

  /// The active control socket, or `null` when unavailable.
  SecureSocket? get hookSocket => _hookSocket;

  /// The update URL returned during an unsupported-version negotiation.
  String? get updateUrl => _updateUrl;

  /// Whether new TCP connections pass Proxy Protocol v2 headers through to the
  /// local downstream service.
  bool get ppv2Enabled {
    final activeCfg = _runtimeCfg;
    if ((_lifecycle?.running ?? false) && activeCfg != null) {
      return activeCfg.ppv2Enabled;
    }
    return _cfg.ppv2Enabled;
  }

  set ppv2Enabled(bool value) => _setPpv2Enabled(value);

  /// Java-compatible alias for the [ppv2Enabled] setter.
  void setPPV2Enabled(bool ppv2Enabled) => _setPpv2Enabled(ppv2Enabled);

  void _setPpv2Enabled(bool ppv2Enabled) {
    _cfg.ppv2Enabled = ppv2Enabled;
    final activeCfg = _runtimeCfg;
    if (activeCfg != null) {
      activeCfg.ppv2Enabled = ppv2Enabled;
    }
    _debug('Runtime PPv2 passthrough switched. ppv2Enabled=$ppv2Enabled');
  }

  NeoLinkAPI setOnStateChanged(StateChangedHandler handler) {
    onStateChanged = handler;
    return this;
  }

  NeoLinkAPI setOnError(ErrorEventHandler handler) {
    onError = handler;
    return this;
  }

  NeoLinkAPI setOnServerMessage(ServerMessageHandler handler) {
    onServerMessage = handler;
    return this;
  }

  NeoLinkAPI setUnsupportedVersionDecision(UnsupportedVersionDecision decision) {
    unsupportedVersionDecision = decision;
    return this;
  }

  NeoLinkAPI setDebugSink(TransformerDebugSink sink) {
    debugSink = sink;
    return this;
  }

  NeoLinkAPI setOnConnect(ConnectionEventHandler handler) {
    onConnect = handler;
    return this;
  }

  NeoLinkAPI setOnDisconnect(ConnectionEventHandler handler) {
    onDisconnect = handler;
    return this;
  }

  NeoLinkAPI setOnTraffic(TrafficEventHandler handler) {
    onTraffic = handler;
    return this;
  }

  NeoLinkAPI setOnConnectNeoFailure(void Function() callback) {
    onConnectNeoFailure = callback;
    return this;
  }

  NeoLinkAPI setOnConnectLocalFailure(void Function() callback) {
    onConnectLocalFailure = callback;
    return this;
  }

  /// Waits for and returns the latest tunnel address announced by the server.
  Future<String> getTunAddr() async {
    while (true) {
      final current = _tunAddr;
      if (current != null) return current;
      final slot = _tunAddrSlot;
      final value = await slot.completer.future;
      if (identical(slot, _tunAddrSlot) && !slot.cancelled && value is String) {
        return value;
      }
    }
  }

  /// Starts the tunnel and completes when the tunnel stops.
  Future<void> start([int connectToNpsTimeoutMillis = _defaultConnectTimeoutMillis]) async {
    if (connectToNpsTimeoutMillis < 1) {
      throw ArgumentError('connectToNpsTimeoutMillis must be greater than 0.');
    }
    if (isActive) {
      _debug('start() ignored because this NeoLinkAPI instance is already active.');
      return;
    }

    final generation = ++_lifecycleGeneration;
    _resetTunAddrState();
    final runtimeCfg = _cfg.copy();
    runtimeCfg.requireStartReady();
    final startupProxyOperator = ProxyOperator(
      runtimeCfg.remoteDomainName,
      runtimeCfg.localDomainName,
      runtimeCfg.proxyIPToNeoServer,
      runtimeCfg.proxyIPToLocalServer,
    );
    _updateUrl = null;
    _lastServerTerminalMessage = null;
    _pendingProtocolSwitch = null;
    _pendingProtocolSwitchRollback = null;
    _runtimeConnectToNpsTimeoutMillis = connectToNpsTimeoutMillis;
    final lifecycle = _Lifecycle(generation);
    final notifyStarting = _moveStateTo(NeoLinkState.starting);
    _lifecycle = lifecycle;
    _runtimeCfg = runtimeCfg;
    _proxyOperator = startupProxyOperator;
    _debug('Starting NeoLinkAPI tunnel. ${_describeRuntimeConfig()}');
    lifecycle.checkAliveThread = CheckAliveThread(
      () => identical(_lifecycle, lifecycle) ? _hookSocket : null,
      () => _lastReceivedTime,
      runtimeCfg.heartBeatPacketDelay,
      (message, cause) {
        if (identical(_lifecycle, lifecycle)) {
          _emitError(message, cause);
        }
      },
      debugEnabled: _isDebugEnabled(),
      debugSink: _emitDebug,
    );
    lifecycle.running = true;
    unawaited(_supervisorTask(lifecycle));
    if (notifyStarting) {
      _emitStateChanged(NeoLinkState.starting);
    }

    try {
      await _awaitStartup(lifecycle);
      await _awaitRuntime(lifecycle);
    } catch (_) {
      await close();
      rethrow;
    }
  }

  /// Sends runtime TCP/UDP dispatch flags (`""`, `T`, `U`, `TU`) to the server.
  Future<void> updateRuntimeProtocolFlags(bool tcpEnabled, bool udpEnabled) async {
    final requestedFlags = _ProtocolFlags(tcpEnabled, udpEnabled);
    final activeHookSocket = _requireActiveHookSocket();
    final activeCfg = _requireRuntimeCfg();
    final currentFlags = _ProtocolFlags.fromCfg(activeCfg);
    if (currentFlags == requestedFlags) {
      _debug('Ignored runtime protocol-switch request because the requested flags already match.');
      return;
    }
    _pendingProtocolSwitchRollback = currentFlags;
    _pendingProtocolSwitch = _ProtocolSwitch(
      currentFlags,
      requestedFlags,
      DateTime.now().millisecondsSinceEpoch + _protocolSwitchGraceMillis,
    );
    await activeHookSocket.sendStr(requestedFlags.asProtocolFlags());
    activeCfg.tcpEnabled = tcpEnabled;
    activeCfg.udpEnabled = udpEnabled;
    _debug('Runtime protocol-switch command sent. flags=${requestedFlags.asProtocolFlags()}');
  }

  /// Closes the tunnel and waits for supervisor cleanup to complete.
  Future<void> close() async {
    final lifecycle = _lifecycle;
    if (_state != NeoLinkState.stopped) {
      _transitionTo(NeoLinkState.stopping);
    }
    _debug('close() requested.');
    if (lifecycle == null) return;
    lifecycle.closeRequested = true;
    lifecycle.running = false;
    lifecycle.checkAliveThread?.requestStop();
    if (!lifecycle.closeSignal.isCompleted) {
      lifecycle.closeSignal.complete();
    }
    await _closeActiveConnection(lifecycle);
    if (identical(_lifecycle, lifecycle)) {
      _pendingProtocolSwitch = null;
      _pendingProtocolSwitchRollback = null;
    }
    _completeStartup(lifecycle, NeoLinkIOException('NeoLinkAPI 启动已取消。'));
    try {
      await lifecycle.cleanup.future;
    } catch (_) {}
  }

  Future<void> _supervisorTask(_Lifecycle lifecycle) async {
    try {
      await _runCore(lifecycle);
    } catch (e) {
      lifecycle.supervisorError ??= e;
    } finally {
      if (!lifecycle.cleanup.isCompleted) lifecycle.cleanup.complete();
      if (!lifecycle.supervisorDone.isCompleted) {
        final error = lifecycle.supervisorError;
        if (error != null) {
          lifecycle.supervisorDone.completeError(error);
        } else {
          lifecycle.supervisorDone.complete();
        }
      }
    }
  }

  Future<void> _runCore(_Lifecycle lifecycle) async {
    try {
      await _connectToNeoServer(lifecycle);
      await _exchangeClientInfoWithServer();
      lifecycle.checkAliveThread?.startThread();
      _transitionTo(NeoLinkState.running);
      _completeStartup(lifecycle, null);
      await _listenForServerCommands(lifecycle);
    } on UnsupportedVersionException catch (e) {
      final runtimeFailure = _isStartupComplete(lifecycle);
      _completeStartup(lifecycle, e);
      if (identical(_lifecycle, lifecycle)) {
        lifecycle.closeRequested = true;
        _transitionTo(NeoLinkState.failed);
        _emitError(e.message, e);
        if (runtimeFailure) lifecycle.supervisorError = e;
      }
    } on NoSuchKeyException catch (e) {
      final runtimeFailure = _isStartupComplete(lifecycle);
      _completeStartup(lifecycle, e);
      if (identical(_lifecycle, lifecycle)) {
        lifecycle.closeRequested = true;
        _transitionTo(NeoLinkState.failed);
        _emitError(e.message, e);
        if (runtimeFailure) lifecycle.supervisorError = e;
      }
    } on NoMoreNetworkFlowException catch (e) {
      final runtimeFailure = _isStartupComplete(lifecycle);
      _completeStartup(lifecycle, e);
      if (identical(_lifecycle, lifecycle)) {
        lifecycle.closeRequested = true;
        _transitionTo(NeoLinkState.failed);
        _emitError(e.message, e);
        if (runtimeFailure) lifecycle.supervisorError = e;
      }
    } on IOException catch (e) {
      final runtimeFailure = _isStartupComplete(lifecycle);
      final IOException failure = _toIOException('NeoLinkAPI 隧道异常停止。', e);
      _completeStartup(lifecycle, failure);
      if (identical(_lifecycle, lifecycle) && lifecycle.running && !lifecycle.closeRequested) {
        _transitionTo(NeoLinkState.failed);
        _emitError('NeoLinkAPI 隧道异常停止。', failure);
        _debugException(failure);
        if (runtimeFailure) lifecycle.supervisorError = failure;
      }
    } catch (e) {
      final IOException failure = _toIOException('NeoLinkAPI 隧道异常停止。', e);
      final runtimeFailure = _isStartupComplete(lifecycle);
      _completeStartup(lifecycle, failure);
      if (identical(_lifecycle, lifecycle) && lifecycle.running && !lifecycle.closeRequested) {
        _transitionTo(NeoLinkState.failed);
        _emitError(_ioExceptionMessage(failure), failure);
        _debugException(failure);
        if (runtimeFailure) lifecycle.supervisorError = failure;
      }
    } finally {
      await _cleanupLifecycle(lifecycle);
    }
  }

  Future<void> _connectToNeoServer(_Lifecycle lifecycle) async {
    final timeoutMillis = _runtimeConnectToNpsTimeoutMillis;
    final cfg = _runtimeCfg!;
    if (_proxyOperator!.hasProxy(ProxyOperator.TO_NEO)) {
      _debug('Connecting to NeoProxyServer hook through per-instance proxy. target='
          '${cfg.remoteDomainName}:${cfg.hookPort}, timeoutMs=$timeoutMillis');
      final secure = await _proxyOperator!.getHandledSecureSocket(ProxyOperator.TO_NEO, cfg.hookPort, timeoutMillis);
      if (!identical(_lifecycle, lifecycle) || lifecycle.closeRequested) {
        await _closeQuietly(secure.close);
        throw NeoLinkIOException('NeoLinkAPI 启动已取消。');
      }
      _hookSocket = secure;
      _registerConnection(lifecycle, secure);
      return;
    }
    _debug('Connecting to NeoProxyServer hook directly. target='
        '${cfg.remoteDomainName}:${cfg.hookPort}, timeoutMs=$timeoutMillis');
    final socket = await _connectSocketDirect(
      cfg.remoteDomainName,
      cfg.hookPort,
      timeoutMillis,
      lifecycle,
      'NeoLinkAPI 启动已取消。',
    );
    final secure = SecureSocket.fromRawSocket(socket);
    if (!identical(_lifecycle, lifecycle) || lifecycle.closeRequested) {
      await _closeQuietly(secure.close);
      throw NeoLinkIOException('NeoLinkAPI 启动已取消。');
    }
    _hookSocket = secure;
    _registerConnection(lifecycle, secure);
  }

  Future<void> _exchangeClientInfoWithServer() async {
    final hook = _hookSocket!;
    final clientInfo = _formatClientInfoString();
    _debug('Sending client handshake. value=${NeoLinkProtocolSupport.maskClientInfo(clientInfo)}');
    await hook.sendStr(clientInfo);
    final serverResponse = await hook.receiveStr();
    if (serverResponse == null) {
      throw NeoLinkIOException('NeoProxyServer 在握手阶段关闭了连接。');
    }
    _debug('Received server handshake response. value=$serverResponse');

    final startupFailure = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(serverResponse);
    if (startupFailure is UnSupportHostVersionException) {
      await _handleUnsupportedVersionResponse(serverResponse);
      throw startupFailure;
    }
    if (startupFailure is NoMoreNetworkFlowException) {
      throw startupFailure;
    }
    if (startupFailure is NoSuchKeyException) {
      throw startupFailure;
    }
    if (startupFailure is IOException) {
      throw startupFailure;
    }
    if (!NeoLinkProtocolSupport.isSuccessfulHandshakeResponse(serverResponse)) {
      throw NeoLinkIOException('NeoProxyServer rejected the tunnel startup: $serverResponse');
    }
    _lastReceivedTime = DateTime.now().millisecondsSinceEpoch;
  }

  Future<void> _handleUnsupportedVersionResponse(String serverResponse) async {
    _updateUrl = null;
    final requestUpdate = _shouldRequestUnsupportedVersionUpdate(serverResponse);
    final hook = _hookSocket!;
    try {
      await hook.sendStr(requestUpdate ? 'true' : 'false');
      if (!requestUpdate) return;
      await hook.sendStr(_updateClientType());
      _updateUrl = NeoLinkProtocolSupport.normalizeUpdateURL(await hook.receiveStr(_updateUrlTimeoutMillis));
      _debug('Unsupported-version update URL negotiated. available=${_updateUrl != null}');
    } on IOException catch (e) {
      _debug('Unable to finish unsupported-version update URL negotiation.');
      _debugException(e);
    }
  }

  String _formatClientInfoString() {
    final cfg = _runtimeCfg!;
    return '${cfg.language};${cfg.clientVersion};${cfg.key};${_ProtocolFlags.fromCfg(cfg).asProtocolFlags()}';
  }

  String _updateClientType() => Platform.isWindows ? 'exe' : 'jar';

  Future<void> _listenForServerCommands(_Lifecycle lifecycle) async {
    final hook = _hookSocket!;
    while (lifecycle.running) {
      final message = await hook.receiveStr();
      if (message == null) break;
      _lastReceivedTime = DateTime.now().millisecondsSinceEpoch;
      _settlePendingProtocolSwitchIfExpired();
      _debug('Received server message. value=$message');
      if (message.startsWith(':>')) {
        await _handleServerCommand(message.substring(2), lifecycle);
      } else {
        _rollbackRuntimeProtocolSwitchIfRejected(message);
        _captureTerminalServerMessage(message);
        _captureTunAddrIfPresent(message);
        _emitServerMessage(message);
        _debug('Ignored non-command server message.');
      }
    }
    throw NeoLinkIOException('NeoProxyServer 连接已关闭。');
  }

  Future<void> _handleServerCommand(String command, _Lifecycle lifecycle) async {
    final parts = command.split(';');
    switch (parts[0]) {
      case 'sendSocketTCP':
        if (_isDispatchEnabled(TransportProtocol.tcp) && parts.length >= 3) {
          _debug('Scheduling TCP tunnel. socketId=${parts[1]}, remoteAddress=${parts[2]}');
          _spawnWorker(lifecycle, () => _createNewTcpConnection(parts[1], parts[2], lifecycle));
        } else {
          _debug('Ignored TCP tunnel command because TCP is disabled or command is malformed.');
        }
        break;
      case 'sendSocketUDP':
        if (_isDispatchEnabled(TransportProtocol.udp) && parts.length >= 3) {
          _debug('Scheduling UDP tunnel. socketId=${parts[1]}, remoteAddress=${parts[2]}');
          _spawnWorker(lifecycle, () => _createNewUdpConnection(parts[1], parts[2], lifecycle));
        } else {
          _debug('Ignored UDP tunnel command because UDP is disabled or command is malformed.');
        }
        break;
      case 'exit':
        final terminalException = NeoLinkProtocolSupport.classifyRuntimeTerminalFailure(_lastServerTerminalMessage);
        await _closeActiveConnection(lifecycle);
        if (terminalException is NoMoreNetworkFlowException) throw terminalException;
        if (terminalException is NoSuchKeyException) throw terminalException;
        if (terminalException is IOException) throw terminalException;
        throw NeoLinkIOException('NeoProxyServer requested tunnel shutdown.');
      case 'exitNoFlow':
        lifecycle.closeRequested = true;
        lifecycle.running = false;
        final exception = NoMoreNetworkFlowException();
        _emitError(exception.message, exception);
        await _closeActiveConnection(lifecycle);
        throw exception;
      default:
        _debug('Ignored unknown server command. value=${parts[0]}');
    }
  }

  Future<void> _createNewTcpConnection(String socketId, String remoteAddress, _Lifecycle lifecycle) async {
    RawConnection? localServerSocket;
    SecureSocket? neoTransferSocket;
    var connectionEventEmitted = false;
    var disconnectHandledByWatcher = false;
    try {
      _debug('Creating TCP tunnel. socketId=$socketId, remoteAddress=$remoteAddress');
      localServerSocket = await _openLocalConnection(lifecycle);
      neoTransferSocket = await _openTransferSocket(lifecycle);
      _registerConnection(lifecycle, localServerSocket);
      _registerConnection(lifecycle, neoTransferSocket);
      await neoTransferSocket.sendStr('TCP;$socketId');

      _emitConnectionEvent(onConnect, TransportProtocol.tcp, remoteAddress);
      connectionEventEmitted = true;

      final debugEnabled = _isDebugEnabled();
      final serverToLocalTask = TCPTransformer.neoToLocal(
        neoTransferSocket,
        localServerSocket,
        _runtimeCfg!.ppv2Enabled,
        debugEnabled: debugEnabled,
        debugSink: _emitDebug,
        trafficSink: (bytes) => _emitTraffic(TransportProtocol.tcp, TrafficDirection.neoToLocal, bytes),
      );
      final localToServerTask = TCPTransformer.localToNeo(
        localServerSocket,
        neoTransferSocket,
        false,
        debugEnabled: debugEnabled,
        debugSink: _emitDebug,
        trafficSink: (bytes) => _emitTraffic(TransportProtocol.tcp, TrafficDirection.localToNeo, bytes),
      );
      final first = _spawnRequiredWorker(lifecycle, serverToLocalTask.run);
      final second = _spawnRequiredWorker(lifecycle, localToServerTask.run);
      final trackedLocal = localServerSocket;
      final trackedTransfer = neoTransferSocket;
      _spawnRequiredWorker(
        lifecycle,
        () => _awaitTransformers(
          TransportProtocol.tcp,
          first,
          second,
          remoteAddress,
          <Object>[trackedLocal, trackedTransfer],
          lifecycle,
        ),
      );
      disconnectHandledByWatcher = true;
    } catch (e) {
      final IOException exception;
      if (localServerSocket == null) {
        _runCallback(onConnectLocalFailure);
        final cfg = _runtimeCfg!;
        exception = _toIOException('连接本地服务失败：${cfg.localDomainName}:${cfg.localPort}', e);
      } else if (neoTransferSocket == null) {
        _runCallback(onConnectNeoFailure);
        final cfg = _runtimeCfg!;
        exception = _toIOException('连接 NeoProxyServer 传输端口失败：${cfg.remoteDomainName}:${cfg.hostConnectPort}', e);
      } else {
        exception = _toIOException('创建 TCP 隧道失败。', e);
      }
      _emitError(_ioExceptionMessage(exception), exception);
      if (localServerSocket != null) {
        await _closeQuietly(localServerSocket.close);
        _unregisterConnection(lifecycle, localServerSocket);
      }
      if (neoTransferSocket != null) {
        await _closeQuietly(neoTransferSocket.close);
        _unregisterConnection(lifecycle, neoTransferSocket);
      }
      if (connectionEventEmitted && !disconnectHandledByWatcher) {
        _emitConnectionEvent(onDisconnect, TransportProtocol.tcp, remoteAddress);
      }
    }
  }

  Future<void> _createNewUdpConnection(String socketId, String remoteAddress, _Lifecycle lifecycle) async {
    SecureSocket? neoTransferSocket;
    RawDatagramSocket? datagramSocket;
    var connectionEventEmitted = false;
    var disconnectHandledByWatcher = false;
    try {
      _debug('Creating UDP tunnel. socketId=$socketId, remoteAddress=$remoteAddress');
      neoTransferSocket = await _openTransferSocket(lifecycle);
      datagramSocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _registerConnection(lifecycle, neoTransferSocket);
      _registerConnection(lifecycle, datagramSocket);
      await neoTransferSocket.sendStr('UDP;$socketId');

      _emitConnectionEvent(onConnect, TransportProtocol.udp, remoteAddress);
      connectionEventEmitted = true;

      final cfg = _runtimeCfg!;
      final debugEnabled = _isDebugEnabled();
      final localToNeoTask = UDPTransformer.localToNeo(
        datagramSocket,
        neoTransferSocket,
        cfg.localDomainName,
        cfg.localPort,
        debugEnabled: debugEnabled,
        debugSink: _emitDebug,
        trafficSink: (bytes) => _emitTraffic(TransportProtocol.udp, TrafficDirection.localToNeo, bytes),
      );
      final neoToLocalTask = UDPTransformer.neoToLocal(
        neoTransferSocket,
        datagramSocket,
        cfg.localDomainName,
        cfg.localPort,
        debugEnabled: debugEnabled,
        debugSink: _emitDebug,
        trafficSink: (bytes) => _emitTraffic(TransportProtocol.udp, TrafficDirection.neoToLocal, bytes),
      );
      final first = _spawnRequiredWorker(lifecycle, localToNeoTask.run);
      final second = _spawnRequiredWorker(lifecycle, neoToLocalTask.run);
      final trackedTransfer = neoTransferSocket;
      final trackedDatagram = datagramSocket;
      _spawnRequiredWorker(
        lifecycle,
        () => _awaitUdpTransformers(first, second, remoteAddress, <Object>[trackedDatagram, trackedTransfer], lifecycle),
      );
      disconnectHandledByWatcher = true;
    } catch (e) {
      final IOException exception;
      if (neoTransferSocket == null) {
        _runCallback(onConnectNeoFailure);
        final cfg = _runtimeCfg!;
        exception = _toIOException('连接 NeoProxyServer 传输端口失败：${cfg.remoteDomainName}:${cfg.hostConnectPort}', e);
      } else {
        exception = _toIOException('创建 UDP 隧道失败。', e);
      }
      _emitError(_ioExceptionMessage(exception), exception);
      if (datagramSocket != null) {
        await _closeQuietly(() async {
          datagramSocket!.close();
        });
        _unregisterConnection(lifecycle, datagramSocket);
      }
      if (neoTransferSocket != null) {
        await _closeQuietly(neoTransferSocket.close);
        _unregisterConnection(lifecycle, neoTransferSocket);
      }
      if (connectionEventEmitted && !disconnectHandledByWatcher) {
        _emitConnectionEvent(onDisconnect, TransportProtocol.udp, remoteAddress);
      }
    }
  }

  Future<RawConnection> _openLocalConnection(_Lifecycle lifecycle) async {
    final cfg = _runtimeCfg!;
    if (_proxyOperator!.hasProxy(ProxyOperator.TO_LOCAL)) {
      _debug('Connecting to local service through per-instance proxy. target='
          '${cfg.localDomainName}:${cfg.localPort}, timeoutMs=$_defaultConnectTimeoutMillis');
      final connection =
          await _proxyOperator!.getHandledConnection(ProxyOperator.TO_LOCAL, cfg.localPort, _defaultConnectTimeoutMillis);
      if (!identical(_lifecycle, lifecycle) || lifecycle.closeRequested) {
        await _closeQuietly(connection.close);
        throw NeoLinkIOException('NeoLinkAPI 隧道已经停止，无法创建新的转发连接。');
      }
      return connection;
    }
    return _connectToLocalRobustly(cfg.localDomainName, cfg.localPort, lifecycle);
  }

  Future<RawConnection> _connectToLocalRobustly(String host, int port, _Lifecycle lifecycle) async {
    final List<InternetAddress> addresses;
    try {
      addresses = await InternetAddress.lookup(host);
    } catch (e) {
      throw NeoLinkIOException('解析本地域名失败：$host', e);
    }
    Object? lastException;
    for (final address in addresses) {
      try {
        _debug('Trying local resolved address. address=${address.address}, port=$port, '
            'timeoutMs=$_defaultConnectTimeoutMillis');
        final socket = await _connectSocketDirect(
          address,
          port,
          _defaultConnectTimeoutMillis,
          lifecycle,
          'NeoLinkAPI 隧道已经停止，无法创建新的转发连接。',
        );
        return RawConnection.fromRawSocket(socket);
      } catch (e) {
        lastException = e;
        _debug('Local resolved address failed. address=${address.address}, port=$port, error=$e');
        if (lifecycle.closeRequested || !identical(_lifecycle, lifecycle)) rethrow;
      }
    }
    if (lastException != null) {
      if (lastException is IOException) throw lastException;
      throw NeoLinkIOException('解析本地域名失败：$host', lastException);
    }
    throw NeoLinkIOException('解析本地域名失败：$host');
  }

  Future<SecureSocket> _openTransferSocket(_Lifecycle lifecycle) async {
    final timeoutMillis = _runtimeConnectToNpsTimeoutMillis;
    final cfg = _runtimeCfg!;
    if (_proxyOperator!.hasProxy(ProxyOperator.TO_NEO)) {
      _debug('Connecting to NeoProxyServer transfer port through per-instance proxy. target='
          '${cfg.remoteDomainName}:${cfg.hostConnectPort}, timeoutMs=$timeoutMillis');
      final secure = await _proxyOperator!
          .getHandledSecureSocket(ProxyOperator.TO_NEO, cfg.hostConnectPort, timeoutMillis);
      if (!identical(_lifecycle, lifecycle) || lifecycle.closeRequested) {
        await _closeQuietly(secure.close);
        throw NeoLinkIOException('NeoLinkAPI 隧道已经停止，无法创建新的转发连接。');
      }
      return secure;
    }
    _debug('Connecting to NeoProxyServer transfer port directly. target='
        '${cfg.remoteDomainName}:${cfg.hostConnectPort}, timeoutMs=$timeoutMillis');
    final socket = await _connectSocketDirect(
      cfg.remoteDomainName,
      cfg.hostConnectPort,
      timeoutMillis,
      lifecycle,
      'NeoLinkAPI 隧道已经停止，无法创建新的转发连接。',
    );
    return SecureSocket.fromRawSocket(socket);
  }

  Future<RawSocket> _connectSocketDirect(
    dynamic host,
    int port,
    int timeoutMillis,
    _Lifecycle lifecycle,
    String closedMessage,
  ) async {
    final completer = Completer<RawSocket>();
    ConnectionTask<RawSocket>? task;
    var abandoned = false;
    Timer? timer;

    RawSocket.startConnect(host, port).then((startedTask) {
      task = startedTask;
      if (abandoned) {
        startedTask.cancel();
        startedTask.socket.ignore();
        return;
      }
      startedTask.socket.then((socket) {
        if (abandoned || completer.isCompleted) {
          socket.close().ignore();
          return;
        }
        completer.complete(socket);
      }, onError: (Object e, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      });
    }, onError: (Object e, StackTrace st) {
      if (!completer.isCompleted) completer.completeError(e, st);
    });

    if (timeoutMillis > 0) {
      timer = Timer(Duration(milliseconds: timeoutMillis), () {
        if (completer.isCompleted) return;
        abandoned = true;
        task?.cancel();
        completer.completeError(SocketException('Connection timed out'));
      });
    }
    lifecycle.closeSignal.future.then((_) {
      if (completer.isCompleted) return;
      abandoned = true;
      task?.cancel();
      completer.completeError(NeoLinkIOException(closedMessage));
    });

    RawSocket socket;
    try {
      socket = await completer.future;
    } catch (e) {
      if (lifecycle.closeRequested || !identical(_lifecycle, lifecycle)) {
        throw NeoLinkIOException(closedMessage);
      }
      rethrow;
    } finally {
      timer?.cancel();
    }
    if (lifecycle.closeRequested || !identical(_lifecycle, lifecycle)) {
      socket.close().ignore();
      throw NeoLinkIOException(closedMessage);
    }
    return socket;
  }

  Future<void> _awaitTransformers(
    TransportProtocol protocol,
    Future<void> first,
    Future<void> second,
    String remoteAddress,
    List<Object> trackedConnections,
    _Lifecycle lifecycle,
  ) async {
    try {
      await first;
    } catch (e) {
      _debugException(e);
    }
    try {
      await second;
    } catch (e) {
      _debugException(e);
    } finally {
      await _closeTracked(trackedConnections);
      for (final connection in trackedConnections) {
        _unregisterConnection(lifecycle, connection);
      }
      _emitConnectionEvent(onDisconnect, protocol, remoteAddress);
    }
  }

  Future<void> _awaitUdpTransformers(
    Future<void> first,
    Future<void> second,
    String remoteAddress,
    List<Object> trackedConnections,
    _Lifecycle lifecycle,
  ) async {
    try {
      await Future.any<void>(<Future<void>>[first, second]);
    } catch (e) {
      _debugException(e);
    } finally {
      await _closeTracked(trackedConnections);
      for (final connection in trackedConnections) {
        _unregisterConnection(lifecycle, connection);
      }
    }
    try {
      await first;
    } catch (e) {
      _debugException(e);
    }
    try {
      await second;
    } catch (e) {
      _debugException(e);
    } finally {
      _emitConnectionEvent(onDisconnect, TransportProtocol.udp, remoteAddress);
    }
  }

  void _spawnWorker(_Lifecycle lifecycle, Future<void> Function() task) {
    if (!identical(_lifecycle, lifecycle) || lifecycle.closeRequested || !lifecycle.running) {
      _debug('Worker task ignored because executor is not available.');
      return;
    }
    late final Future<void> future;
    future = Future<void>.microtask(() async {
      try {
        await task();
      } catch (e) {
        _debugException(e);
      } finally {
        lifecycle.workers.remove(future);
      }
    });
    lifecycle.workers.add(future);
  }

  Future<void> _spawnRequiredWorker(_Lifecycle lifecycle, Future<void> Function() task) {
    _requireWorkerExecutor(lifecycle);
    late final Future<void> future;
    future = Future<void>.microtask(() async {
      try {
        await task();
      } catch (e) {
        _debugException(e);
      } finally {
        lifecycle.workers.remove(future);
      }
    });
    lifecycle.workers.add(future);
    return future;
  }

  void _requireWorkerExecutor(_Lifecycle lifecycle) {
    if (!identical(_lifecycle, lifecycle) || lifecycle.closeRequested || !lifecycle.running) {
      throw NeoLinkIOException('NeoLinkAPI 隧道已经停止，无法创建新的转发连接。');
    }
  }

  Future<void> _awaitStartup(_Lifecycle lifecycle) async {
    try {
      await lifecycle.startup.future;
    } catch (e) {
      if (e is IOException ||
          e is UnsupportedVersionException ||
          e is NoSuchKeyException ||
          e is NoMoreNetworkFlowException ||
          e is Error) {
        rethrow;
      }
      throw NeoLinkIOException('NeoLinkAPI 启动失败。', e);
    }
  }

  Future<void> _awaitRuntime(_Lifecycle lifecycle) async {
    try {
      await lifecycle.supervisorDone.future;
    } catch (e) {
      if (e is IOException ||
          e is UnsupportedVersionException ||
          e is NoSuchKeyException ||
          e is NoMoreNetworkFlowException ||
          e is Error ||
          e is ArgumentError ||
          e is StateError) {
        rethrow;
      }
      throw NeoLinkIOException('NeoLinkAPI 运行失败。', e);
    }
  }

  void _completeStartup(_Lifecycle lifecycle, Object? failure) {
    if (!identical(_lifecycle, lifecycle)) return;
    final future = lifecycle.startup;
    if (future.isCompleted) return;
    if (failure == null) {
      future.complete();
    } else {
      lifecycle.startupError = failure;
      future.completeError(failure);
    }
  }

  bool _isStartupComplete(_Lifecycle lifecycle) =>
      identical(_lifecycle, lifecycle) && lifecycle.startup.isCompleted && !_startupFailed(lifecycle);

  static bool _startupFailed(_Lifecycle lifecycle) {
    // A startup completer completed with an error is tracked via the flag below.
    return lifecycle.startupError != null;
  }

  Future<void> _cleanupLifecycle(_Lifecycle lifecycle) async {
    if (!identical(_lifecycle, lifecycle)) {
      _debug('Ignoring cleanup from a stale lifecycle generation. generation=${lifecycle.generation}');
      final staleHeartbeat = lifecycle.checkAliveThread;
      if (staleHeartbeat != null) {
        await staleHeartbeat.stopThread();
      }
      if (!lifecycle.cleanup.isCompleted) lifecycle.cleanup.complete();
      return;
    }
    final heartbeat = lifecycle.checkAliveThread;
    if (heartbeat != null) {
      await heartbeat.stopThread();
    }
    await _closeActiveConnection(lifecycle);
    lifecycle.running = false;
    _pendingProtocolSwitch = null;
    _pendingProtocolSwitchRollback = null;
    _resetTunAddrState();
    final notifyStopped = _moveStateTo(NeoLinkState.stopped);
    if (!lifecycle.cleanup.isCompleted) lifecycle.cleanup.complete();
    if (notifyStopped) {
      _emitStateChanged(NeoLinkState.stopped);
    }
  }

  Future<void> _closeActiveConnection(_Lifecycle lifecycle) async {
    _debug('Closing active control and transfer connections.');
    if (identical(_lifecycle, lifecycle)) {
      final hook = _hookSocket;
      _hookSocket = null;
      if (hook != null) {
        await _closeQuietly(hook.close);
      }
    }
    final snapshot = lifecycle.activeConnections.toList();
    for (final connection in snapshot) {
      await _closeQuietly(() => _closeObject(connection));
      lifecycle.activeConnections.remove(connection);
    }
  }

  Future<void> _closeTracked(List<Object> connections) async {
    for (final connection in connections) {
      await _closeQuietly(() => _closeObject(connection));
    }
  }

  Future<void> _closeObject(Object connection) async {
    if (connection is SecureSocket) {
      await connection.close();
    } else if (connection is RawConnection) {
      await connection.close();
    } else if (connection is RawDatagramSocket) {
      connection.close();
    } else if (connection is RawSocket) {
      await connection.close();
    } else if (connection is Socket) {
      connection.destroy();
    }
  }

  Future<void> _closeQuietly(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {}
  }

  void _registerConnection(_Lifecycle lifecycle, Object connection) {
    lifecycle.activeConnections.add(connection);
  }

  void _unregisterConnection(_Lifecycle lifecycle, Object? connection) {
    if (connection != null) {
      lifecycle.activeConnections.remove(connection);
    }
  }

  void _emitConnectionEvent(ConnectionEventHandler? handler, TransportProtocol protocol, String remoteAddress) {
    if (handler == null) return;
    final activeCfg = _runtimeCfg;
    if (activeCfg == null) return;
    final target = NeoLinkAddress(activeCfg.localDomainName, activeCfg.localPort);
    try {
      handler(protocol, NeoLinkProtocolSupport.parseRemoteAddress(remoteAddress, _unknownHost), target);
    } catch (e) {
      _debugException(e);
    }
  }

  void _emitTraffic(TransportProtocol protocol, TrafficDirection direction, int bytes) {
    if (bytes <= 0) return;
    final handler = onTraffic;
    if (handler == null) return;
    try {
      handler(protocol, direction, bytes);
    } catch (e) {
      _debugException(e);
    }
  }

  void _runCallback(void Function()? callback) {
    if (callback == null) return;
    try {
      callback();
    } catch (e) {
      _debugException(e);
    }
  }

  void _emitError(String message, Object? cause) {
    final handler = onError;
    if (handler != null) {
      try {
        handler(message, cause);
      } catch (e) {
        _debugException(e);
      }
    }
    _debug('ERROR: $message');
    if (cause is Exception) {
      _debugException(cause);
    }
  }

  void _emitServerMessage(String message) {
    final handler = onServerMessage;
    if (handler == null) return;
    try {
      handler(message);
    } catch (e) {
      _debugException(e);
    }
  }

  void _captureTunAddrIfPresent(String message) {
    final parsedTunAddr = NeoLinkProtocolSupport.parseTunAddrMessage(message);
    if (parsedTunAddr == null) return;
    _tunAddr = parsedTunAddr;
    final slot = _tunAddrSlot;
    if (!slot.completer.isCompleted) {
      slot.completer.complete(parsedTunAddr);
    }
    _debug('Tunnel address received from NeoProxyServer. value=$parsedTunAddr');
  }

  void _resetTunAddrState() {
    final previous = _tunAddrSlot;
    _tunAddr = null;
    _tunAddrSlot = _TunAddrSlot();
    previous.cancelled = true;
    if (!previous.completer.isCompleted) {
      previous.completer.complete(_tunAddrCancelled);
    }
  }

  void _captureTerminalServerMessage(String message) {
    if (NeoLinkProtocolSupport.classifyRuntimeTerminalFailure(message) != null) {
      _lastServerTerminalMessage = message;
    }
  }

  bool _isDispatchEnabled(TransportProtocol protocol) {
    _settlePendingProtocolSwitchIfExpired();
    final activeCfg = _runtimeCfg!;
    final configuredEnabled = protocol == TransportProtocol.tcp ? activeCfg.tcpEnabled : activeCfg.udpEnabled;
    final activeSwitch = _pendingProtocolSwitch;
    if (activeSwitch == null) return configuredEnabled;
    return activeSwitch.accepts(protocol);
  }

  void _settlePendingProtocolSwitchIfExpired() {
    final activeSwitch = _pendingProtocolSwitch;
    if (activeSwitch == null || !activeSwitch.isExpired(DateTime.now().millisecondsSinceEpoch)) return;
    _pendingProtocolSwitch = null;
    _pendingProtocolSwitchRollback = null;
    _debug('Runtime protocol-switch grace window elapsed. committedFlags='
        '${activeSwitch.requested.asProtocolFlags()}');
  }

  bool _shouldRequestUnsupportedVersionUpdate(String serverResponse) {
    final decision = unsupportedVersionDecision;
    if (decision == null) return true;
    try {
      return decision(serverResponse);
    } catch (e) {
      _debugException(e);
      return false;
    }
  }

  void _transitionTo(NeoLinkState newState) {
    if (_moveStateTo(newState)) {
      _emitStateChanged(newState);
    }
  }

  bool _moveStateTo(NeoLinkState newState) {
    if (_state == newState) return false;
    _state = newState;
    return true;
  }

  void _emitStateChanged(NeoLinkState newState) {
    final handler = onStateChanged;
    if (handler == null) return;
    try {
      handler(newState);
    } catch (e) {
      _debugException(e);
    }
  }

  NeoLinkCfg _requireRuntimeCfg() {
    final activeCfg = _runtimeCfg;
    if (activeCfg == null) {
      throw NeoLinkIOException('NeoLinkAPI runtime configuration is not available.');
    }
    return activeCfg;
  }

  SecureSocket _requireActiveHookSocket() {
    final lifecycle = _lifecycle;
    final activeHookSocket = _hookSocket;
    if (lifecycle == null || !lifecycle.running || activeHookSocket == null || activeHookSocket.isClosed) {
      throw NeoLinkIOException('NeoLinkAPI control channel is not active.');
    }
    return activeHookSocket;
  }

  void _rollbackRuntimeProtocolSwitchIfRejected(String message) {
    if (!NeoLinkProtocolSupport.isNoMorePortResponse(message)) return;
    final rollbackFlags = _pendingProtocolSwitchRollback;
    final activeCfg = _runtimeCfg;
    if (rollbackFlags == null || activeCfg == null) return;
    activeCfg.tcpEnabled = rollbackFlags.tcpEnabled;
    activeCfg.udpEnabled = rollbackFlags.udpEnabled;
    _pendingProtocolSwitchRollback = null;
    _pendingProtocolSwitch = null;
    _debug('Runtime protocol-switch rejected by NeoProxyServer. Rolled local flags back to '
        '${rollbackFlags.asProtocolFlags()}');
  }

  bool _isDebugEnabled() {
    final activeCfg = _runtimeCfg;
    return Debugger.enabled || (activeCfg != null ? activeCfg.debugMsg : _cfg.debugMsg);
  }

  void _debug(String message) {
    if (!_isDebugEnabled()) return;
    _emitDebug(message, null);
  }

  void _debugException(Object? e) {
    if (!_isDebugEnabled() || e == null) return;
    _emitDebug(null, e);
  }

  void _emitDebug(String? message, Object? cause) {
    final sink = debugSink;
    if (sink != null) {
      try {
        sink(message, cause);
      } catch (_) {
        // Debug callbacks are observational and must not affect the tunnel.
      }
      return;
    }
    Debugger.emit(message, cause);
  }

  String _describeRuntimeConfig() {
    final activeCfg = _runtimeCfg!;
    return 'remote=${activeCfg.remoteDomainName}'
        ', hookPort=${activeCfg.hookPort}'
        ', connectPort=${activeCfg.hostConnectPort}'
        ', local=${activeCfg.localDomainName}:${activeCfg.localPort}'
        ', language=${activeCfg.language}'
        ', tcpEnabled=${activeCfg.tcpEnabled}'
        ', udpEnabled=${activeCfg.udpEnabled}'
        ', ppv2Enabled=${activeCfg.ppv2Enabled}'
        ', heartbeatDelayMs=${activeCfg.heartBeatPacketDelay}'
        ', proxyToNeo=${activeCfg.proxyIPToNeoServer.trim().isEmpty ? 'direct' : 'configured'}'
        ', proxyToLocal=${activeCfg.proxyIPToLocalServer.trim().isEmpty ? 'direct' : 'configured'}'
        ', connectToNpsTimeoutMs=$_runtimeConnectToNpsTimeoutMillis'
        ', connectToLocalTimeoutMs=$_defaultConnectTimeoutMillis';
  }

  IOException _toIOException(String message, Object cause) {
    if (cause is NeoLinkIOException) return cause;
    if (cause is SocketException) return NeoLinkIOException(cause.message, cause);
    if (cause is IOException) return cause;
    return NeoLinkIOException(message, cause);
  }

  static String _ioExceptionMessage(Object error) {
    if (error is NeoLinkIOException) return error.message;
    if (error is NoMorePortException) return error.message;
    if (error is PortOccupiedException) return error.message;
    return error.toString();
  }
}
