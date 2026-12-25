import 'dart:typed_data';

import 'debugger.dart';
import 'raw_connection.dart';
import 'secure_socket.dart';
import 'transformer_types.dart';

const List<int> _ppv2Signature = <int>[
  0x0D, 0x0A, 0x0D, 0x0A, 0x00, 0x0D, 0x0A, 0x51, 0x55, 0x49, 0x54, 0x0A, //
];
const int _ppv2MinHeaderLength = 16;
const int _bufferLength = 65535;

/// Bidirectional TCP forwarding worker with Proxy Protocol v2 stripping or
/// pass-through on the NEO -> LOCAL direction.
class TCPTransformer {
  static const int MODE_NEO_TO_LOCAL = 0;
  static const int MODE_LOCAL_TO_NEO = 1;

  final RawConnection _plainSocket;
  final SecureSocket _secureSocket;
  final int _mode;
  final bool _enableProxyProtocol;
  final bool _debugEnabled;
  final TransformerDebugSink _debugSink;
  final TrafficSink _trafficSink;

  /// Creates a NEO -> LOCAL transformer (frames from [secureSender] are written
  /// to [localReceiver]).
  TCPTransformer.neoToLocal(
    SecureSocket secureSender,
    RawConnection localReceiver,
    bool enableProxyProtocol, {
    bool? debugEnabled,
    TransformerDebugSink? debugSink,
    TrafficSink? trafficSink,
  })  : _secureSocket = secureSender,
        _plainSocket = localReceiver,
        _mode = MODE_NEO_TO_LOCAL,
        _enableProxyProtocol = enableProxyProtocol,
        _debugEnabled = debugEnabled ?? Debugger.enabled,
        _debugSink = debugSink ?? _defaultDebugSink,
        _trafficSink = trafficSink ?? _noopTrafficSink;

  /// Creates a LOCAL -> NEO transformer (bytes read from [localSender] are sent
  /// as frames through [secureReceiver]).
  TCPTransformer.localToNeo(
    RawConnection localSender,
    SecureSocket secureReceiver,
    bool enableProxyProtocol, {
    bool? debugEnabled,
    TransformerDebugSink? debugSink,
    TrafficSink? trafficSink,
  })  : _plainSocket = localSender,
        _secureSocket = secureReceiver,
        _mode = MODE_LOCAL_TO_NEO,
        _enableProxyProtocol = enableProxyProtocol,
        _debugEnabled = debugEnabled ?? Debugger.enabled,
        _debugSink = debugSink ?? _defaultDebugSink,
        _trafficSink = trafficSink ?? _noopTrafficSink;

  static void _noopTrafficSink(int bytes) {}

  static void _defaultDebugSink(String? message, Object? cause) {
    if (message != null) {
      Debugger.emit(message, null);
    }
    if (cause is Exception) {
      Debugger.emit(null, cause);
    }
  }

  /// Runs the forwarding loop until EOF or error.
  Future<void> run() async {
    try {
      debug('TCP transformer started. mode=${_mode == MODE_NEO_TO_LOCAL ? 'NEO_TO_LOCAL' : 'LOCAL_TO_NEO'}'
          ', ppv2Enabled=$_enableProxyProtocol');
      if (_mode == MODE_NEO_TO_LOCAL) {
        await _transferDataToLocalServer();
      } else {
        await _transferDataToNeoServer();
      }
    } catch (e) {
      debugException(e);
    } finally {
      debug('TCP transformer finished.');
    }
  }

  Future<void> _transferDataToNeoServer() async {
    try {
      while (true) {
        final chunk = await _plainSocket.readSome(_bufferLength);
        if (chunk == null) break;
        if (chunk.isEmpty) continue;
        debug('Forwarding TCP bytes from local service to NeoProxyServer. bytes=${chunk.length}');
        await _secureSocket.sendBytesRange(chunk, 0, chunk.length);
        _emitTraffic(chunk.length);
      }
      debug('Local TCP stream reached EOF. Sending NeoProxyServer EOF frame.');
      await _secureSocket.sendBytes(null);
    } catch (e) {
      debugException(e);
    }
  }

  Future<void> _transferDataToLocalServer() async {
    final stripper = _ProxyProtocolStripper(_enableProxyProtocol, debug);
    try {
      while (true) {
        final data = await _secureSocket.receiveBytes();
        if (data == null) break;
        if (data.isEmpty) continue;
        debug('Received TCP frame from NeoProxyServer. bytes=${data.length}');
        final forwardData = stripper.accept(data);
        if (forwardData != null && forwardData.isNotEmpty) {
          await _plainSocket.writeAll(forwardData);
          _emitTraffic(forwardData.length);
        }
      }
      final trailing = stripper.finish();
      if (trailing.isNotEmpty) {
        await _plainSocket.writeAll(trailing);
        _emitTraffic(trailing.length);
      }
      debug('NeoProxyServer TCP stream reached EOF.');
      await _shutdownLocalOutput();
    } catch (e) {
      debugException(e);
      await _shutdownLocalOutput();
    }
  }

  Future<void> _shutdownLocalOutput() async {
    try {
      await _plainSocket.shutdownOutput();
    } catch (_) {}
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
      // Debug callbacks are observational and must not disturb forwarding.
    }
  }

  void _emitTraffic(int bytes) {
    if (bytes <= 0) return;
    try {
      _trafficSink(bytes);
    } catch (_) {
      // Traffic callbacks are observational and must not disturb forwarding.
    }
  }
}

class _ProxyProtocolStripper {
  final bool _passThroughProxyProtocol;
  final void Function(String message) _debug;
  BytesBuilder? _pendingFirstFrame = BytesBuilder(copy: false);
  bool _decided = false;

  _ProxyProtocolStripper(this._passThroughProxyProtocol, this._debug);

  static bool _isSignature(Uint8List data) {
    if (data.length < _ppv2Signature.length) return false;
    for (var i = 0; i < _ppv2Signature.length; i++) {
      if (data[i] != _ppv2Signature[i]) return false;
    }
    return true;
  }

  static int _declaredHeaderLength(Uint8List data) =>
      _ppv2MinHeaderLength + (((data[14] & 0xFF) << 8) | (data[15] & 0xFF));

  Uint8List? accept(Uint8List data) {
    if (_decided) return data;
    _pendingFirstFrame!.add(data);
    final buffered = _pendingFirstFrame!.toBytes();
    if (buffered.length < _ppv2Signature.length) {
      return null;
    }
    if (!_isSignature(buffered)) {
      _decided = true;
      _pendingFirstFrame = null;
      return buffered;
    }
    if (buffered.length < _ppv2MinHeaderLength) {
      return null;
    }
    final headerLength = _declaredHeaderLength(buffered);
    if (buffered.length < headerLength) {
      return null;
    }
    _decided = true;
    _pendingFirstFrame = null;
    if (_passThroughProxyProtocol) {
      _debug('Proxy Protocol v2 header detected and passed through to local service.');
      return buffered;
    }
    _debug('Proxy Protocol v2 header detected and stripped. headerBytes=$headerLength');
    if (buffered.length == headerLength) {
      return Uint8List(0);
    }
    return Uint8List.sublistView(buffered, headerLength);
  }

  Uint8List finish() {
    if (_decided || _pendingFirstFrame == null) return Uint8List(0);
    _decided = true;
    final buffered = _pendingFirstFrame!.toBytes();
    _pendingFirstFrame = null;
    if (!_passThroughProxyProtocol && _couldBeIncompleteHeader(buffered)) {
      _debug('Incomplete Proxy Protocol v2 header discarded. bufferedBytes=${buffered.length}');
      return Uint8List(0);
    }
    return buffered;
  }

  static bool _couldBeIncompleteHeader(Uint8List buffered) {
    if (buffered.length >= _ppv2Signature.length) {
      return _isSignature(buffered);
    }
    for (var i = 0; i < buffered.length; i++) {
      if (buffered[i] != _ppv2Signature[i]) return false;
    }
    return buffered.isNotEmpty;
  }
}
