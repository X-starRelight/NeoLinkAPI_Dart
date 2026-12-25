import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

class _SecurePair {
  final SecureServerSocket serverSocket;
  final SecureSocket client;
  final SecureSocket server;

  _SecurePair(this.serverSocket, this.client, this.server);

  Future<void> close() async {
    await client.close();
    await server.close();
    await serverSocket.close();
  }
}

Future<_SecurePair> _openPair() async {
  final serverSocket = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
  final acceptFuture = serverSocket.accept();
  final client = await SecureSocket.connect('127.0.0.1', serverSocket.localPort);
  final server = await acceptFuture;
  return _SecurePair(serverSocket, client, server);
}

Future<void> _handshake(_SecurePair pair) async {
  final results = await Future.wait<Object?>([
    pair.client.sendStr('handshake'),
    pair.server.receiveStr(),
  ]);
  expect(results[1], 'handshake');
}

void main() {
  group('SecureSocket frames', () {
    late _SecurePair pair;

    setUp(() async {
      pair = await _openPair();
    });

    tearDown(() async {
      await pair.close();
    });

    test('X25519 handshake and string frames', () async {
      await _handshake(pair);
      await pair.client.sendStr('你好, NeoLink');
      expect(await pair.server.receiveStr(), '你好, NeoLink');

      await pair.server.sendStr('reply');
      expect(await pair.client.receiveStr(), 'reply');
    });

    test('binary and int frames round-trip', () async {
      await _handshake(pair);
      final payload = Uint8List.fromList(List<int>.generate(1024, (i) => i & 0xFF));
      await pair.client.sendBytes(payload);
      expect(await pair.server.receiveBytes(), payload);

      await pair.server.sendInt(-123456789);
      expect(await pair.client.receiveInt(), -123456789);

      await pair.client.sendBytesRange([1, 2, 3, 4, 5], 1, 3);
      expect(await pair.server.receiveBytes(), [2, 3, 4]);
      expect(() => pair.client.sendBytesRange([1, 2], 2, 1), throwsArgumentError);
    });

    test('null sends an EOF frame and receive returns null', () async {
      await _handshake(pair);
      await pair.client.sendStr(null);
      expect(await pair.server.receiveStr(), isNull);

      await pair.client.sendBytes(null);
      expect(await pair.server.receiveBytes(), isNull);
    });

    test('wrong frame type is reported with a stable message', () async {
      await _handshake(pair);
      await pair.client.sendBytes([1, 2, 3]);
      await expectLater(
        pair.server.receiveStr(),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Unexpected frame type for string receive: 2',
        )),
      );
    });

    test('receive timeout raises NeoLinkTimeoutException', () async {
      await _handshake(pair);
      await expectLater(pair.server.receiveStr(80), throwsA(isA<NeoLinkTimeoutException>()));
    });

    test('packet size limit is enforced and configurable', () async {
      expect(() => SecureSocket.maxAllowedPacketSize = 0, throwsArgumentError);
      expect(() => SecureSocket.defaultConnectTimeoutMillis = -1, throwsArgumentError);
      await _handshake(pair);
      final previous = SecureSocket.maxAllowedPacketSize;
      try {
        SecureSocket.maxAllowedPacketSize = 8;
        await pair.client.sendStr('too big for limit');
        await expectLater(
          pair.server.receiveStr(),
          throwsA(isA<NeoLinkIOException>().having(
            (e) => e.message,
            'message',
            contains('Packet too large'),
          )),
        );
      } finally {
        SecureSocket.maxAllowedPacketSize = previous;
      }
    });

    test('peer close while waiting for a frame raises EOF exception', () async {
      await _handshake(pair);
      await pair.client.close();
      await expectLater(
        pair.server.receiveStr(),
        throwsA(isA<NeoLinkIOException>()),
      );
    });
  });

  group('SecureSocket handshake failures', () {
    test('invalid public key fails handshake', () async {
      final serverSocket = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
      addTearDown(serverSocket.close);
      final acceptFuture = serverSocket.accept();
      final raw = await Socket.connect('127.0.0.1', serverSocket.localPort);
      addTearDown(raw.destroy);
      final header = Uint8List(4);
      ByteData.sublistView(header).setUint32(0, 3, Endian.big);
      raw.add([...header, 1, 2, 3]);
      await raw.flush();

      final secure = await acceptFuture;
      await expectLater(
        secure.receiveStr(),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          contains('Invalid X25519 public key'),
        )),
      );
    });

    test('server handshake timeout message', () async {
      final previousTimeout = SecureServerSocket.zombieDefenseTimeout;
      expect(SecureServerSocket.setZombieDefenseTimeout(120), isTrue);
      expect(SecureServerSocket.setZombieDefenseTimeout(-1), isFalse);
      final serverSocket = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
      addTearDown(() async {
        SecureServerSocket.setZombieDefenseTimeout(previousTimeout);
        await serverSocket.close();
      });
      final acceptFuture = serverSocket.accept();
      final raw = await Socket.connect('127.0.0.1', serverSocket.localPort);
      addTearDown(raw.destroy);
      // Read the server's public key but never answer.
      raw.listen((_) {});
      final secure = await acceptFuture;
      await expectLater(
        secure.receiveStr(),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Handshake timeout - client unresponsive (Zombie Connection blocked)',
        )),
      );
    });

    test('disconnected socket operations fail cleanly', () async {
      final socket = SecureSocket();
      await expectLater(socket.sendStr('x'), throwsA(isA<NeoLinkIOException>()));
      await socket.close();
      await socket.close();
    });
  });
}
