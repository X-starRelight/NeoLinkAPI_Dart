import 'dart:async';

import 'debugger.dart';
import 'secure_socket.dart';
import 'transformer_types.dart';

/// Per-instance heartbeat loop mirroring Java's `CheckAliveThread`.
class CheckAliveThread {
  static const String heartbeatPacket = 'PING';
  static const int maxConsecutiveFailures = 5;
  static const int heartbeatIdleMillis = 2000;

  final SecureSocket? Function() _hookSocketSupplier;
  final int Function() _lastReceivedTimeSupplier;
  final int _heartbeatPacketDelay;
  final void Function(String message, Object? cause) _errorHandler;
  final bool _debugEnabled;
  final TransformerDebugSink _debugSink;

  bool _running = false;
  Timer? _timer;
  int _failureCount = 0;
  Future<void>? _currentTick;

  CheckAliveThread(
    this._hookSocketSupplier,
    this._lastReceivedTimeSupplier,
    int heartbeatPacketDelay,
    this._errorHandler, {
    bool? debugEnabled,
    TransformerDebugSink? debugSink,
  })  : _heartbeatPacketDelay = _requirePositive(heartbeatPacketDelay, 'heartbeatPacketDelay'),
        _debugEnabled = debugEnabled ?? Debugger.enabled,
        _debugSink = debugSink ?? _defaultDebugSink;

  static int _requirePositive(int value, String fieldName) {
    if (value < 1) {
      throw ArgumentError('$fieldName must be greater than 0.');
    }
    return value;
  }

  static void _defaultDebugSink(String? message, Object? cause) {
    if (message != null) {
      Debugger.emit(message, null);
    }
    if (cause is Exception) {
      Debugger.emit(null, cause);
    }
  }

  bool get isRunning => _running;

  /// Starts the heartbeat loop. Calling this while already running is a no-op.
  void startThread() {
    if (_running) return;
    _running = true;
    debug('Heartbeat thread started.');
    _timer = Timer.periodic(Duration(milliseconds: _heartbeatPacketDelay), (_) => _launchTick());
    _launchTick();
  }

  /// Requests the heartbeat loop to stop without waiting for an in-flight tick.
  void requestStop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
  }

  /// Stops the heartbeat loop and waits (up to 3 seconds) for an in-flight tick.
  Future<void> stopThread() async {
    if (!_running && _timer == null) return;
    requestStop();
    debug('Heartbeat thread stop requested.');
    final tick = _currentTick;
    if (tick != null) {
      try {
        await tick.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        // Give up waiting for a blocked socket write, mirroring join(3000).
      } catch (_) {}
    }
    debug('Heartbeat thread stopped.');
  }

  void _launchTick() {
    if (!_running) return;
    if (_currentTick != null) return;
    final future = _tick();
    _currentTick = future;
    future.whenComplete(() {
      if (identical(_currentTick, future)) {
        _currentTick = null;
      }
    });
  }

  Future<void> _tick() async {
    try {
      if (!_running) return;
      final hookSocket = _hookSocketSupplier();
      if (hookSocket == null || hookSocket.isClosed) {
        debug('Heartbeat loop stopped because hook socket is not available.');
        _stopLoop();
        return;
      }
      final now = DateTime.now().millisecondsSinceEpoch;
      final timeSinceLastReceived = now - _lastReceivedTimeSupplier();
      if (timeSinceLastReceived > heartbeatIdleMillis) {
        try {
          await hookSocket.sendStr(heartbeatPacket);
          debug('Heartbeat PING sent after $timeSinceLastReceived ms idle.');
          _failureCount = 0;
        } catch (e) {
          _failureCount++;
          debug('Heartbeat PING failed. consecutiveFailures=$_failureCount');
          if (_failureCount >= maxConsecutiveFailures) {
            debugException(e);
            try {
              _errorHandler('NeoProxyServer heartbeat failed.', e);
            } catch (_) {
              // Error callbacks are isolated from the heartbeat loop.
            }
            try {
              await hookSocket.close();
            } catch (_) {}
            _stopLoop();
            return;
          }
        }
      } else {
        _failureCount = 0;
      }
    } catch (e) {
      debugException(e);
    }
  }

  void _stopLoop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
  }

  void debug(String message) {
    if (!_debugEnabled) return;
    _emitDebug(message, null);
  }

  void debugException(Object? error) {
    if (!_debugEnabled || error == null) return;
    _emitDebug(null, error);
  }

  void _emitDebug(String? message, Object? cause) {
    try {
      _debugSink(message, cause);
    } catch (_) {
      // Debug callbacks are observational and must not disturb heartbeats.
    }
  }
}
