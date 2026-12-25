import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'async_utils.dart';
import 'exceptions.dart';

class _PendingRead {
  final int maxBytes;
  final bool allowPartial;
  final String eofMessage;
  final Completer<Uint8List?> completer;
  Timer? timer;

  _PendingRead(this.maxBytes, this.allowPartial, this.eofMessage, this.completer);
}

/// Buffered, timeout-aware wrapper around a connected [RawSocket] used by
/// [SecureSocket] and the forwarding transformers.
class RawConnection {
  final RawSocket _socket;
  final String _remoteHost;
  final int _remotePort;
  final int _localPort;
  final InternetAddress _localAddress;
  final List<Uint8List> _chunks = <Uint8List>[];
  final AsyncMutex _writeMutex = AsyncMutex();
  int _headOffset = 0;
  int _buffered = 0;
  bool _eof = false;
  Object? _readError;
  bool _inputShutdown = false;
  bool _outputShutdown = false;
  bool _closed = false;
  bool _socketClosed = false;
  StreamSubscription<RawSocketEvent>? _subscription;
  _PendingRead? _pendingRead;
  Completer<void>? _writeWaiter;

  RawConnection._(this._socket)
      : _remoteHost = _safeRemoteHost(_socket),
        _remotePort = _safeRemotePort(_socket),
        _localPort = _safeLocalPort(_socket),
        _localAddress = _safeLocalAddress(_socket) {
    _subscription = _socket.listen(_onEvent, onError: _onError, onDone: _onDone, cancelOnError: false);
  }

  static String _safeRemoteHost(RawSocket socket) {
    try {
      return socket.remoteAddress.address;
    } catch (_) {
      return '';
    }
  }

  static int _safeRemotePort(RawSocket socket) {
    try {
      return socket.remotePort;
    } catch (_) {
      return -1;
    }
  }

  static int _safeLocalPort(RawSocket socket) {
    try {
      return socket.port;
    } catch (_) {
      return -1;
    }
  }

  static InternetAddress _safeLocalAddress(RawSocket socket) {
    try {
      return socket.address;
    } catch (_) {
      return InternetAddress.loopbackIPv4;
    }
  }

  /// Wraps an already-connected raw socket.
  factory RawConnection.fromRawSocket(RawSocket socket) {
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {
      // Best effort; matches Java configureSocket swallowing failures.
    }
    return RawConnection._(socket);
  }

  /// Opens a TCP connection to [host]:[port].
  static Future<RawConnection> connect(dynamic host, int port, {int timeoutMillis = 5000}) async {
    if (timeoutMillis < 0) {
      throw ArgumentError('Timeout must be zero or positive');
    }
    final completer = Completer<RawConnection>();
    ConnectionTask<RawSocket>? task;
    var timedOut = false;
    Timer? timer;

    RawSocket.startConnect(host, port).then((startedTask) {
      task = startedTask;
      if (timedOut) {
        startedTask.cancel();
        startedTask.socket.ignore();
        return;
      }
      startedTask.socket.then((socket) {
        if (timedOut || completer.isCompleted) {
          socket.close().ignore();
          return;
        }
        try {
          completer.complete(RawConnection.fromRawSocket(socket));
        } catch (e, st) {
          socket.close().ignore();
          if (!completer.isCompleted) completer.completeError(e, st);
        }
      }, onError: (Object e, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      });
    }, onError: (Object e, StackTrace st) {
      if (!completer.isCompleted) completer.completeError(e, st);
    });

    if (timeoutMillis > 0) {
      timer = Timer(Duration(milliseconds: timeoutMillis), () {
        if (completer.isCompleted) return;
        timedOut = true;
        task?.cancel();
        completer.completeError(NeoLinkIOException('Connection timed out'));
      });
    }
    try {
      return await completer.future;
    } finally {
      timer?.cancel();
    }
  }

  RawSocket get rawSocket => _socket;

  String get remoteHost => _remoteHost;

  int get remotePort => _remotePort;

  int get localPort => _localPort;

  InternetAddress get localAddress => _localAddress;

  bool get isClosed => _closed;

  bool get isInputShutdown => _inputShutdown;

  bool get isOutputShutdown => _outputShutdown;

  void _onEvent(RawSocketEvent event) {
    switch (event) {
      case RawSocketEvent.read:
        _drainReads();
        break;
      case RawSocketEvent.write:
        _completeWriteWaiter();
        break;
      case RawSocketEvent.readClosed:
        _drainReads();
        _eof = true;
        _trySatisfyPending();
        break;
      case RawSocketEvent.closed:
        _eof = true;
        _socketClosed = true;
        _failWriteWaiter(NeoLinkIOException('Connection broken'));
        _trySatisfyPending();
        break;
    }
  }

  void _drainReads() {
    if (_closed || _inputShutdown) return;
    while (true) {
      Uint8List? data;
      try {
        // On Windows RawSocket.read() can throw instead of returning null
        // once the receive buffer is drained, so consult available() first.
        final available = _socket.available();
        if (available <= 0) break;
        data = _socket.read(available);
      } catch (e) {
        _readError = e;
        _eof = true;
        break;
      }
      if (data == null) break;
      if (data.isEmpty) continue;
      _chunks.add(data);
      _buffered += data.length;
    }
    _trySatisfyPending();
  }

  void _onDone() {
    _eof = true;
    _socketClosed = true;
    _failWriteWaiter(NeoLinkIOException('Connection broken'));
    _trySatisfyPending();
  }

  void _onError(Object error, StackTrace stackTrace) {
    _readError = error;
    _eof = true;
    _failWriteWaiter(NeoLinkIOException('Connection broken', error));
    _trySatisfyPending();
  }

  void _completeWriteWaiter() {
    final waiter = _writeWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _writeWaiter = null;
      waiter.complete();
    }
  }

  void _failWriteWaiter(Object error) {
    final waiter = _writeWaiter;
    if (waiter != null && !waiter.isCompleted) {
      _writeWaiter = null;
      waiter.completeError(error);
    }
  }

  Future<void> _waitWritable() {
    if (_writeWaiter != null) {
      return Future<void>.error(StateError('Concurrent writes are not supported'));
    }
    final waiter = Completer<void>();
    _writeWaiter = waiter;
    try {
      _socket.writeEventsEnabled = true;
    } catch (e) {
      _writeWaiter = null;
      return Future<void>.error(NeoLinkIOException('Connection broken', e));
    }
    return waiter.future;
  }

  Uint8List _take(int maxBytes) {
    final takeCount = _buffered < maxBytes ? _buffered : maxBytes;
    final out = Uint8List(takeCount);
    var written = 0;
    while (written < takeCount && _chunks.isNotEmpty) {
      final first = _chunks.first;
      final available = first.length - _headOffset;
      final need = takeCount - written;
      final copyCount = available < need ? available : need;
      out.setRange(written, written + copyCount, first, _headOffset);
      written += copyCount;
      _headOffset += copyCount;
      if (_headOffset >= first.length) {
        _chunks.removeAt(0);
        _headOffset = 0;
      }
    }
    _buffered -= written;
    return out;
  }

  void _trySatisfyPending() {
    final pending = _pendingRead;
    if (pending == null) return;
    final canSatisfy = _buffered >= pending.maxBytes || (pending.allowPartial && _buffered > 0);
    if (canSatisfy) {
      _pendingRead = null;
      pending.timer?.cancel();
      pending.completer.complete(_take(pending.maxBytes));
      return;
    }
    if (!_eof) return;
    _pendingRead = null;
    pending.timer?.cancel();
    if (pending.allowPartial) {
      if (_buffered > 0) {
        pending.completer.complete(_take(pending.maxBytes));
      } else if (_readError != null) {
        pending.completer.completeError(NeoLinkIOException('Connection broken', _readError));
      } else {
        pending.completer.complete(null);
      }
      return;
    }
    final partial = _take(pending.maxBytes);
    if (partial.isNotEmpty) {
      pending.completer.completeError(NeoLinkEOFException(pending.eofMessage, partial.length));
    } else if (_readError != null) {
      pending.completer.completeError(NeoLinkIOException('Connection broken', _readError));
    } else {
      pending.completer.completeError(NeoLinkEOFException(pending.eofMessage, 0));
    }
  }

  /// Reads exactly [length] bytes or throws [NeoLinkEOFException] /
  /// [NeoLinkTimeoutException] (with the number of partially read bytes).
  Future<Uint8List> readExact(
    int length, {
    int timeoutMillis = 0,
    String eofMessage = 'Connection closed by peer',
    String timeoutMessage = 'Read timed out',
  }) {
    if (length < 0) throw ArgumentError('length must not be negative');
    if (length == 0) return Future<Uint8List>.value(Uint8List(0));
    if (_closed || (_inputShutdown && _buffered == 0)) {
      return Future<Uint8List>.error(NeoLinkEOFException(eofMessage, 0));
    }
    if (_buffered >= length) {
      return Future<Uint8List>.value(_take(length));
    }
    if (_pendingRead != null) {
      return Future<Uint8List>.error(StateError('Concurrent reads are not supported'));
    }
    final completer = Completer<Uint8List?>();
    final pending = _PendingRead(length, false, eofMessage, completer);
    _pendingRead = pending;
    if (timeoutMillis > 0) {
      pending.timer = Timer(Duration(milliseconds: timeoutMillis), () {
        if (!identical(_pendingRead, pending)) return;
        _pendingRead = null;
        final partial = _take(length);
        completer.completeError(NeoLinkTimeoutException(timeoutMessage, partial.length));
      });
    }
    _trySatisfyPending();
    return completer.future.then((value) => value ?? Uint8List(0));
  }

  /// Reads up to [maxLength] bytes. Returns `null` at end of stream.
  Future<Uint8List?> readSome(int maxLength, {int timeoutMillis = 0}) {
    if (maxLength <= 0) throw ArgumentError('maxLength must be positive');
    if (_buffered > 0) return Future<Uint8List?>.value(_take(maxLength));
    if (_closed || _inputShutdown || _eof) {
      if (_readError != null && !_closed && !_inputShutdown) {
        return Future<Uint8List?>.error(NeoLinkIOException('Connection broken', _readError));
      }
      return Future<Uint8List?>.value(null);
    }
    if (_pendingRead != null) {
      return Future<Uint8List?>.error(StateError('Concurrent reads are not supported'));
    }
    final completer = Completer<Uint8List?>();
    final pending = _PendingRead(maxLength, true, 'Connection closed by peer', completer);
    _pendingRead = pending;
    if (timeoutMillis > 0) {
      pending.timer = Timer(Duration(milliseconds: timeoutMillis), () {
        if (!identical(_pendingRead, pending)) return;
        _pendingRead = null;
        completer.completeError(NeoLinkTimeoutException('Read timed out', 0));
      });
    }
    _trySatisfyPending();
    return completer.future;
  }

  /// Writes all bytes to the socket, waiting for write readiness when the
  /// kernel send buffer is full.
  Future<void> writeAll(List<int> data) {
    return _writeMutex.run(() async {
      if (_closed || _outputShutdown || _socketClosed) {
        throw NeoLinkIOException('Connection broken');
      }
      if (data.isEmpty) return;
      final bytes = data is Uint8List ? data : Uint8List.fromList(data);
      var offset = 0;
      while (offset < bytes.length) {
        if (_closed || _outputShutdown || _socketClosed) {
          throw NeoLinkIOException('Connection broken');
        }
        int written;
        try {
          written = _socket.write(bytes, offset, bytes.length - offset);
        } catch (e) {
          throw NeoLinkIOException('Connection broken', e);
        }
        if (written > 0) {
          offset += written;
          continue;
        }
        if (written < 0) {
          throw NeoLinkIOException('Connection broken');
        }
        await _waitWritable();
      }
    });
  }

  /// Half-closes the read side; subsequent reads observe end-of-stream.
  Future<void> shutdownInput() async {
    if (_closed || _inputShutdown) return;
    _inputShutdown = true;
    _eof = true;
    _trySatisfyPending();
    try {
      _socket.shutdown(SocketDirection.receive);
    } catch (_) {
      // Ignore: the peer may already have closed the connection.
    }
  }

  /// Half-closes the write side.
  Future<void> shutdownOutput() async {
    if (_closed || _outputShutdown) return;
    _outputShutdown = true;
    try {
      _socket.shutdown(SocketDirection.send);
    } catch (_) {
      // Ignore: socket may already be closed.
    }
  }

  /// Closes the underlying socket and releases all resources.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _socketClosed = true;
    final pending = _pendingRead;
    _pendingRead = null;
    if (pending != null) {
      pending.timer?.cancel();
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(NeoLinkIOException('Connection broken'));
      }
    }
    _failWriteWaiter(NeoLinkIOException('Connection broken'));
    try {
      await _subscription?.cancel();
    } catch (_) {}
    _subscription = null;
    try {
      await _socket.close();
    } catch (_) {}
  }
}



