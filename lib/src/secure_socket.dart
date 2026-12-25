import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:cryptography/cryptography.dart';

import 'async_utils.dart';
import 'exceptions.dart';
import 'neolink_state.dart';
import 'raw_connection.dart';

const int _frameTypeString = 0x01;
const int _frameTypeBytes = 0x02;
const int _frameTypeInt = 0x03;
const int _frameTypeEof = 0x04;
const int _intPayloadLength = 4;
const int _gcmIvLength = 12;
const int _gcmTagLength = 16;
const List<int> _x25519SpkiPrefix = <int>[
  0x30, 0x2a, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x6e, 0x03, 0x21, 0x00, //
];

class _EncryptedFrame {
  final int type;
  final Uint8List payload;

  const _EncryptedFrame(this.type, this.payload);
}

/// Encrypted frame socket compatible with NeoLink's `top.ceroxe.api.net.SecureSocket`.
class SecureSocket {
  static int _maxAllowedPacketSize = 64 * 1024 * 1024;
  static int _defaultConnectTimeoutMillis = 5000;

  static final X25519 _x25519 = X25519();
  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Random _random = Random.secure();

  final AsyncMutex _handshakeLock = AsyncMutex();
  final AsyncMutex _readLock = AsyncMutex();
  final AsyncMutex _writeLock = AsyncMutex();

  RawConnection? _connection;
  SecretKey? _aesKey;
  bool _handshakeCompleted = false;
  bool _serverMode = false;
  bool _connectionClosed = false;
  bool _connectionBroken = false;
  int _soTimeout = 0;
  int _serverHandshakeTimeoutMillis = 0;

  static int get maxAllowedPacketSize => _maxAllowedPacketSize;

  static set maxAllowedPacketSize(int size) {
    if (size <= 0) {
      throw ArgumentError('Size must be positive');
    }
    _maxAllowedPacketSize = size;
  }

  static int get defaultConnectTimeoutMillis => _defaultConnectTimeoutMillis;

  static set defaultConnectTimeoutMillis(int timeoutMillis) {
    if (timeoutMillis < 0) {
      throw ArgumentError('Timeout must be zero or positive');
    }
    _defaultConnectTimeoutMillis = timeoutMillis;
  }

  /// Creates a disconnected socket; call [connect] before use.
  SecureSocket();

  /// Wraps an already-connected connection. The handshake is deferred until
  /// the first read or write.
  SecureSocket.fromConnection(RawConnection connection) : _connection = connection;

  /// Wraps an already-connected raw [RawSocket]. The handshake is deferred.
  SecureSocket.fromRawSocket(RawSocket socket) : _connection = RawConnection.fromRawSocket(socket);

  /// Connects to [host]:[port] without performing the handshake yet.
  static Future<SecureSocket> connect(String host, int port,
      {int? connectTimeoutMillis, InternetAddress? sourceAddress}) async {
    final timeout = connectTimeoutMillis ?? _defaultConnectTimeoutMillis;
    if (timeout < 0) {
      throw ArgumentError('Timeout must be zero or positive');
    }
    final connection = await RawConnection.connect(host, port, timeoutMillis: timeout);
    return SecureSocket.fromConnection(connection);
  }

  /// Switches this socket into server mode so the next operation performs the
  /// server half of the X25519 handshake.
  void initServerMode() {
    _serverMode = true;
    _handshakeCompleted = false;
  }

  /// Used by [SecureServerSocket] to apply the zombie-defense handshake timeout.
  void setServerHandshakeTimeout(int timeoutMillis) {
    _serverHandshakeTimeoutMillis = timeoutMillis;
  }

  int get soTimeout => _soTimeout;

  set soTimeout(int timeout) {
    if (timeout < 0) {
      throw ArgumentError('Timeout must be zero or positive');
    }
    _soTimeout = timeout;
  }

  bool get isClosed => _connectionClosed || _connectionBroken;

  bool get isConnected => _connection != null && !isClosed;

  bool get isConnectionBroken => _connectionBroken;

  bool get isInputShutdown => _connection?.isInputShutdown ?? false;

  bool get isOutputShutdown => _connection?.isOutputShutdown ?? false;

  int get port => _connection?.remotePort ?? -1;

  int get localPort => _connection?.localPort ?? -1;

  String get remoteHost => _connection?.remoteHost ?? '';

  NeoLinkAddress? get remoteSocketAddress =>
      _connection == null ? null : NeoLinkAddress(_connection!.remoteHost, _connection!.remotePort);

  NeoLinkAddress? get localSocketAddress =>
      _connection == null ? null : NeoLinkAddress(_connection!.rawSocket.address.address, _connection!.localPort);

  void _ensureConnected() {
    if (_connection == null) {
      throw NeoLinkIOException('Socket is not connected');
    }
  }

  Future<void> ensureHandshake() async {
    _ensureConnected();
    if (_handshakeCompleted) return;
    await _handshakeLock.run(() async {
      if (_handshakeCompleted) return;
      if (_connectionBroken || _connectionClosed) {
        throw NeoLinkIOException('Connection closed');
      }
      if (_serverMode) {
        try {
          await _performServerHandshake();
          _soTimeout = 0;
        } catch (e) {
          await close();
          if (e is NeoLinkIOException) rethrow;
          if (e is IOException) {
            throw NeoLinkIOException(e.toString(), e);
          }
          throw NeoLinkIOException('Handshake failed', e);
        }
      } else if (_aesKey == null) {
        await _performClientHandshake();
      }
      _handshakeCompleted = true;
    });
  }

  Future<void> _performServerHandshake() async {
    final keyPair = await _x25519.newKeyPair();
    final publicKey = await keyPair.extractPublicKey();
    final spki = _encodeSpki(publicKey.bytes);
    await _writeRawPacket(spki);

    final timeout = _soTimeout > 0 ? _soTimeout : _serverHandshakeTimeoutMillis;
    Uint8List otherKey;
    try {
      otherKey = await _readRawPacket(timeoutMillis: timeout);
    } on NeoLinkTimeoutException catch (e) {
      throw NeoLinkIOException('Handshake timeout - client unresponsive (Zombie Connection blocked)', e);
    }
    final remoteRaw = _decodeSpki(otherKey);
    await _deriveSharedSecret(keyPair, remoteRaw);
  }

  Future<void> _performClientHandshake() async {
    _ensureConnected();
    try {
      final serverKey = await _readRawPacket(timeoutMillis: _soTimeout > 0 ? _soTimeout : 0);
      final serverRaw = _decodeSpki(serverKey);
      final keyPair = await _x25519.newKeyPair();
      final publicKey = await keyPair.extractPublicKey();
      await _writeRawPacket(_encodeSpki(publicKey.bytes));
      await _deriveSharedSecret(keyPair, serverRaw);
      _handshakeCompleted = true;
    } catch (e) {
      await close();
      if (e is NeoLinkIOException) rethrow;
      if (e is IOException) rethrow;
      throw NeoLinkIOException('Client handshake failed', e);
    }
  }

  static Uint8List _encodeSpki(List<int> rawKey) {
    final out = Uint8List(_x25519SpkiPrefix.length + rawKey.length);
    out.setRange(0, _x25519SpkiPrefix.length, _x25519SpkiPrefix);
    out.setRange(_x25519SpkiPrefix.length, out.length, rawKey);
    return out;
  }

  static Uint8List _decodeSpki(Uint8List der) {
    if (der.length != _x25519SpkiPrefix.length + 32) {
      throw NeoLinkIOException('Invalid X25519 public key length: ${der.length}');
    }
    for (var i = 0; i < _x25519SpkiPrefix.length; i++) {
      if (der[i] != _x25519SpkiPrefix[i]) {
        throw NeoLinkIOException('Invalid X25519 public key');
      }
    }
    return Uint8List.sublistView(der, _x25519SpkiPrefix.length);
  }

  Future<void> _deriveSharedSecret(KeyPair keyPair, Uint8List remoteRawKey) async {
    final remotePublicKey = SimplePublicKey(remoteRawKey, type: KeyPairType.x25519);
    final shared = await _x25519.sharedSecretKey(keyPair: keyPair, remotePublicKey: remotePublicKey);
    final secretBytes = await shared.extractBytes();
    final aesKeyBytes = crypto.sha256.convert(secretBytes).bytes;
    _aesKey = SecretKey(aesKeyBytes);
  }

  Future<void> _writeRawPacket(Uint8List data) async {
    if (_connectionBroken) {
      throw NeoLinkIOException('Connection broken');
    }
    final conn = _connection;
    if (conn == null) {
      throw NeoLinkIOException('Socket is not connected');
    }
    final header = Uint8List(4);
    ByteData.sublistView(header).setUint32(0, data.length, Endian.big);
    await _writeLock.run(() async {
      await conn.writeAll(header);
      if (data.isNotEmpty) {
        await conn.writeAll(data);
      }
    });
  }

  Future<Uint8List> _readRawPacket({int timeoutMillis = 0}) async {
    if (_connectionBroken) {
      throw NeoLinkIOException('Connection broken');
    }
    final conn = _connection;
    if (conn == null) {
      throw NeoLinkIOException('Socket is not connected');
    }

    Uint8List lenBytes;
    try {
      lenBytes = await conn.readExact(
        4,
        timeoutMillis: timeoutMillis,
        eofMessage: 'Connection closed by peer',
        timeoutMessage: 'Read timed out',
      );
    } on NeoLinkTimeoutException catch (e) {
      if (e.partialBytes > 0) {
        await _markConnectionBroken();
        throw NeoLinkIOException('Read timed out during packet header - connection corrupt', e);
      }
      rethrow;
    } on NeoLinkEOFException catch (e) {
      if (e.partialBytes > 0) {
        await _markConnectionBroken();
      }
      throw NeoLinkEOFException('Connection closed by peer', e.partialBytes);
    } on IOException catch (e) {
      await _markConnectionBroken();
      throw NeoLinkIOException('Connection broken', e);
    }

    final len = ByteData.sublistView(lenBytes).getInt32(0, Endian.big);
    if (len < 0) {
      throw NeoLinkIOException('Negative packet length: $len');
    }
    if (len > _maxAllowedPacketSize) {
      await _markConnectionBroken();
      throw NeoLinkIOException('Packet too large: $len (Max: $_maxAllowedPacketSize)');
    }
    if (len == 0) {
      return Uint8List(0);
    }

    try {
      return await conn.readExact(
        len,
        timeoutMillis: timeoutMillis,
        eofMessage: 'Expected $len bytes, but connection closed',
        timeoutMessage: 'Read timed out during packet body - connection corrupt',
      );
    } on NeoLinkTimeoutException catch (e) {
      await _markConnectionBroken();
      throw NeoLinkIOException('Read timed out during packet body - connection corrupt', e);
    } on NeoLinkEOFException catch (e) {
      await _markConnectionBroken();
      throw NeoLinkEOFException(e.message, e.partialBytes);
    } on IOException catch (e) {
      await _markConnectionBroken();
      throw NeoLinkIOException('Connection broken', e);
    }
  }

  Future<Uint8List> _encrypt(Uint8List plaintext) async {
    final key = _aesKey;
    if (key == null) {
      throw NeoLinkIOException('Connection broken');
    }
    final iv = Uint8List(_gcmIvLength);
    for (var i = 0; i < _gcmIvLength; i++) {
      iv[i] = _random.nextInt(256);
    }
    final box = await _aesGcm.encrypt(plaintext, secretKey: key, nonce: iv);
    final macBytes = box.mac.bytes;
    final out = Uint8List(_gcmIvLength + box.cipherText.length + macBytes.length);
    out.setRange(0, _gcmIvLength, iv);
    out.setRange(_gcmIvLength, _gcmIvLength + box.cipherText.length, box.cipherText);
    out.setRange(_gcmIvLength + box.cipherText.length, out.length, macBytes);
    return out;
  }

  Future<Uint8List> _decrypt(Uint8List encrypted) async {
    final key = _aesKey;
    if (key == null) {
      throw NeoLinkIOException('Connection broken');
    }
    if (encrypted.length <= _gcmIvLength + _gcmTagLength - 1) {
      throw StateError('Encrypted data too short');
    }
    final nonce = Uint8List.sublistView(encrypted, 0, _gcmIvLength);
    final cipherText = Uint8List.sublistView(encrypted, _gcmIvLength, encrypted.length - _gcmTagLength);
    final tag = Uint8List.sublistView(encrypted, encrypted.length - _gcmTagLength);
    final clear = await _aesGcm.decrypt(
      SecretBox(cipherText, nonce: nonce, mac: Mac(tag)),
      secretKey: key,
    );
    return Uint8List.fromList(clear);
  }

  Future<int> _sendEncryptedFrame(int frameType, Uint8List payload) async {
    final plainFrame = Uint8List(payload.length + 1);
    plainFrame[0] = frameType;
    plainFrame.setRange(1, plainFrame.length, payload);
    try {
      final encrypted = await _encrypt(plainFrame);
      await _writeRawPacket(encrypted);
      return 4 + encrypted.length;
    } on NeoLinkIOException catch (e) {
      if (_looksLikeBrokenPipe(e)) {
        await _markConnectionBroken();
      }
      rethrow;
    } on IOException catch (e) {
      await _markConnectionBroken();
      throw NeoLinkIOException(e.toString(), e);
    }
  }

  static bool _looksLikeBrokenPipe(NeoLinkIOException e) {
    final text = '${e.message} ${e.cause ?? ''}'.toLowerCase();
    return text.contains('broken pipe') ||
        text.contains('connection reset') ||
        text.contains('socket closed') ||
        text.contains('connection closed') ||
        text.contains('connection broken') ||
        text.contains('software caused connection abort') ||
        e.cause is SocketException ||
        e.cause is NeoLinkEOFException;
  }

  Future<void> _markConnectionBroken() async {
    if (_connectionBroken) return;
    _connectionBroken = true;
    await _closeInternal();
  }

  Future<void> _closeInternal() async {
    if (_connectionClosed) return;
    _connectionClosed = true;
    _connectionBroken = true;
    final conn = _connection;
    if (conn != null) {
      await conn.close();
    }
  }

  /// Sends a UTF-8 string frame. Passing `null` sends an EOF frame.
  Future<int> sendStr(String? message) async {
    await ensureHandshake();
    if (_connectionBroken) return -1;
    if (message == null) {
      return _sendEncryptedFrame(_frameTypeEof, Uint8List(0));
    }
    return _sendEncryptedFrame(_frameTypeString, Uint8List.fromList(utf8.encode(message)));
  }

  /// Receives a string frame, returning `null` for an EOF frame.
  Future<String?> receiveStr([int timeoutMillis = 0]) async {
    await ensureHandshake();
    final frame = await _receiveFrame(timeoutMillis);
    if (frame.type == _frameTypeEof) return null;
    if (frame.type != _frameTypeString) {
      throw NeoLinkIOException('Unexpected frame type for string receive: ${frame.type}');
    }
    return utf8.decode(frame.payload, allowMalformed: true);
  }

  /// Sends a binary frame. Passing `null` sends an EOF frame.
  Future<int> sendBytes(List<int>? data) async {
    await ensureHandshake();
    if (_connectionBroken) return -1;
    if (data == null) {
      return _sendEncryptedFrame(_frameTypeEof, Uint8List(0));
    }
    return _sendEncryptedFrame(_frameTypeBytes, Uint8List.fromList(data));
  }

  /// Sends a slice of [data] as a binary frame.
  Future<int> sendBytesRange(List<int>? data, int offset, int length) async {
    await ensureHandshake();
    if (_connectionBroken) return -1;
    if (data == null) {
      return _sendEncryptedFrame(_frameTypeEof, Uint8List(0));
    }
    if (offset < 0 || length < 0 || offset > data.length - length) {
      throw ArgumentError('Invalid offset or length');
    }
    final slice = Uint8List(length);
    if (length > 0) {
      slice.setRange(0, length, data, offset);
    }
    return _sendEncryptedFrame(_frameTypeBytes, slice);
  }

  /// Receives a binary frame, returning `null` for an EOF frame.
  Future<Uint8List?> receiveBytes([int timeoutMillis = 0]) async {
    await ensureHandshake();
    final frame = await _receiveFrame(timeoutMillis);
    if (frame.type == _frameTypeEof) return null;
    if (frame.type != _frameTypeBytes) {
      throw NeoLinkIOException('Unexpected frame type for byte receive: ${frame.type}');
    }
    return frame.payload;
  }

  /// Sends a 32-bit integer frame.
  Future<int> sendInt(int value) async {
    await ensureHandshake();
    if (_connectionBroken) return -1;
    final bytes = Uint8List(4);
    ByteData.sublistView(bytes).setInt32(0, value, Endian.big);
    return _sendEncryptedFrame(_frameTypeInt, bytes);
  }

  /// Receives a 32-bit integer frame.
  Future<int> receiveInt([int timeoutMillis = 0]) async {
    await ensureHandshake();
    final frame = await _receiveFrame(timeoutMillis);
    if (frame.type != _frameTypeInt) {
      throw NeoLinkIOException('Unexpected frame type for int receive: ${frame.type}');
    }
    if (frame.payload.length != _intPayloadLength) {
      throw NeoLinkIOException('Invalid int payload length: ${frame.payload.length}');
    }
    return ByteData.sublistView(frame.payload).getInt32(0, Endian.big);
  }

  Future<_EncryptedFrame> _receiveFrame(int timeoutMillis) async {
    final decrypted = await _readLock.run(() async {
      if (_connectionBroken) {
        throw NeoLinkIOException('Connection broken');
      }
      final encrypted = await _readRawPacket(timeoutMillis: timeoutMillis);
      if (encrypted.isEmpty) {
        await _markConnectionBroken();
        throw NeoLinkIOException('Invalid encrypted packet: empty raw packet');
      }
      try {
        return await _decrypt(encrypted);
      } catch (e) {
        await _markConnectionBroken();
        throw NeoLinkIOException('Encrypted frame authentication failed', e);
      }
    });
    if (decrypted.isEmpty) {
      throw NeoLinkIOException('Invalid frame: missing frame type');
    }
    final frameType = decrypted[0];
    final payloadLength = decrypted.length - 1;
    final payload = payloadLength == 0
        ? Uint8List(0)
        : Uint8List.sublistView(decrypted, 1);
    if (frameType == _frameTypeEof && payloadLength != 0) {
      throw NeoLinkIOException('Invalid EOF frame payload length: $payloadLength');
    }
    if (frameType == _frameTypeInt && payloadLength != _intPayloadLength) {
      throw NeoLinkIOException('Invalid int frame payload length: $payloadLength');
    }
    if (frameType != _frameTypeString &&
        frameType != _frameTypeBytes &&
        frameType != _frameTypeInt &&
        frameType != _frameTypeEof) {
      throw NeoLinkIOException('Unknown frame type: $frameType');
    }
    return _EncryptedFrame(frameType, payload);
  }

  /// Half-closes the read direction.
  Future<void> shutdownInput() async {
    final conn = _connection;
    if (conn != null && !_connectionClosed) {
      await conn.shutdownInput();
    }
  }

  /// Half-closes the write direction.
  Future<void> shutdownOutput() async {
    final conn = _connection;
    if (conn != null && !_connectionClosed) {
      await conn.shutdownOutput();
    }
  }

  /// Closes the socket. Calling this more than once is a no-op.
  Future<void> close() async {
    if (_connectionClosed) return;
    await _closeInternal();
  }
}

/// Server-side acceptor producing [SecureSocket] instances with deferred
/// server-mode handshakes.
class SecureServerSocket {
  static int _zombieDefenseTimeout = 5000;

  final RawServerSocket _serverSocket;
  final int _localPort;
  final Set<String> _ignoreIPs = <String>{};
  final List<SecureSocket> _pending = <SecureSocket>[];
  final List<Completer<SecureSocket>> _waiters = <Completer<SecureSocket>>[];
  StreamSubscription<RawSocket>? _subscription;
  bool _closed = false;

  SecureServerSocket._(this._serverSocket, this._localPort) {
    _subscription = _serverSocket.listen(_onIncoming, onError: _onServerError, onDone: _onServerDone);
  }

  /// Binds a listening socket on [port].
  static Future<SecureServerSocket> bind(int port, {InternetAddress? address}) async {
    final serverSocket = await RawServerSocket.bind(
      address ?? InternetAddress.anyIPv6,
      port,
      v6Only: false,
    );
    return SecureServerSocket._(serverSocket, serverSocket.port);
  }

  static int get zombieDefenseTimeout => _zombieDefenseTimeout;

  static bool setZombieDefenseTimeout(int zombieDefenseTimeout) {
    if (zombieDefenseTimeout >= 0) {
      _zombieDefenseTimeout = zombieDefenseTimeout;
      return true;
    }
    return false;
  }

  void addIgnoreIP(String ip) {
    _ignoreIPs.add(ip);
  }

  bool removeIgnoreIP(String ip) => _ignoreIPs.remove(ip);

  List<String> get ignoreIPs => List<String>.unmodifiable(_ignoreIPs.toList());

  void _onIncoming(RawSocket socket) {
    if (_closed) {
      socket.close().ignore();
      return;
    }
    String remoteAddress = '';
    try {
      remoteAddress = socket.remoteAddress.address;
    } catch (_) {}
    if (_ignoreIPs.contains(remoteAddress)) {
      socket.close().ignore();
      return;
    }
    try {
      final secureSocket = SecureSocket.fromRawSocket(socket);
      secureSocket.initServerMode();
      secureSocket.setServerHandshakeTimeout(_zombieDefenseTimeout);
      if (_waiters.isNotEmpty) {
        final waiter = _waiters.removeAt(0);
        waiter.complete(secureSocket);
      } else {
        _pending.add(secureSocket);
      }
    } catch (_) {
      socket.close().ignore();
    }
  }

  void _onServerError(Object error, StackTrace stackTrace) {
    _failWaiters(NeoLinkIOException('ServerSocket is closed', error));
  }

  void _onServerDone() {
    _failWaiters(NeoLinkIOException('ServerSocket is closed'));
  }

  void _failWaiters(Object error) {
    while (_waiters.isNotEmpty) {
      final waiter = _waiters.removeAt(0);
      if (!waiter.isCompleted) {
        waiter.completeError(error);
      }
    }
  }

  /// Waits for and returns the next accepted [SecureSocket].
  Future<SecureSocket> accept() {
    if (_pending.isNotEmpty) {
      return Future<SecureSocket>.value(_pending.removeAt(0));
    }
    if (_closed) {
      return Future<SecureSocket>.error(NeoLinkIOException('ServerSocket is closed'));
    }
    final completer = Completer<SecureSocket>();
    _waiters.add(completer);
    return completer.future;
  }

  /// Closes the listening socket and fails any pending [accept] waiters.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _failWaiters(NeoLinkIOException('ServerSocket is closed'));
    try {
      await _subscription?.cancel();
    } catch (_) {}
    _subscription = null;
    try {
      await _serverSocket.close();
    } catch (_) {}
  }

  bool get isClosed => _closed;

  int get localPort => _closed ? -1 : _localPort;

  String get hostAddress => _serverSocket.address.address;
}
