import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

Future<void> _waitFor(bool Function() condition, {Duration timeout = const Duration(seconds: 3)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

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

Future<_SecurePair> _openSecurePair() async {
  final serverSocket = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
  final acceptFuture = serverSocket.accept();
  final client = await SecureSocket.connect('127.0.0.1', serverSocket.localPort);
  final server = await acceptFuture;
  final results = await Future.wait<Object?>([
    client.sendStr('ready'),
    server.receiveStr(),
  ]);
  expect(results[1], 'ready');
  return _SecurePair(serverSocket, client, server);
}

class _LocalTcpPair {
  final ServerSocket listener;
  final RawConnection connection;
  final Socket peer;
  final BytesBuilder received = BytesBuilder();
  bool peerDone = false;

  _LocalTcpPair(this.listener, this.connection, this.peer);

  static Future<_LocalTcpPair> open() async {
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final peerFuture = listener.first;
    final connection = await RawConnection.connect('127.0.0.1', listener.port);
    final peer = await peerFuture;
    final pair = _LocalTcpPair(listener, connection, peer);
    peer.listen(pair.received.add, onDone: () {
      pair.peerDone = true;
    }, onError: (_) {
      pair.peerDone = true;
    });
    return pair;
  }

  Future<void> close() async {
    await connection.close();
    peer.destroy();
    await listener.close();
  }
}

List<int> _ppv2Header({int extra = 4}) => <int>[
      0x0D, 0x0A, 0x0D, 0x0A, 0x00, 0x0D, 0x0A, 0x51, 0x55, 0x49, 0x54, 0x0A,
      0x21, 0x11, 0x00, extra,
      ...List<int>.filled(extra, 0x7F),
    ];

void main() {
  group('UDPTransformer serialization', () {
    test('round-trips IPv4 and IPv6 packets', () {
      final transformer = UDPTransformer.localToNeo(
        // The socket is never touched by the pure serialization helpers.
        _UnusedDatagramSocket.instance,
        SecureSocket(),
        '127.0.0.1',
        1,
      );

      final ipv4 = DatagramPacket(
        Uint8List.fromList([1, 2, 3, 4]),
        InternetAddress('127.0.0.1'),
        53000,
      );
      final serialized4 = transformer.serializeDatagramPacket(ipv4);
      expect(serialized4.length, 18 + 4);
      final view = ByteData.sublistView(serialized4);
      expect(view.getUint32(0, Endian.big), 0xDEADBEEF);
      expect(view.getInt32(4, Endian.big), 4);
      expect(view.getInt32(8, Endian.big), 4);
      expect(view.getUint16(16, Endian.big), 53000);
      final decoded4 = UDPTransformer.deserializeToDatagramPacket(serialized4)!;
      expect(decoded4.data, [1, 2, 3, 4]);
      expect(decoded4.address.address, '127.0.0.1');
      expect(decoded4.port, 53000);
      expect(decoded4.length, 4);
      expect(decoded4.offset, 0);

      final ipv6 = DatagramPacket(
        Uint8List.fromList([9, 8, 7]),
        InternetAddress('2001:db8::1'),
        443,
      );
      final serialized6 = transformer.serializeDatagramPacket(ipv6);
      expect(serialized6.length, 14 + 16 + 3);
      final decoded6 = UDPTransformer.deserializeToDatagramPacket(serialized6)!;
      expect(decoded6.data, [9, 8, 7]);
      expect(decoded6.address.address, '2001:db8::1');
      expect(decoded6.port, 443);
    });

    test('empty payload is valid', () {
      final transformer = UDPTransformer.localToNeo(
        _UnusedDatagramSocket.instance,
        SecureSocket(),
        '127.0.0.1',
        1,
      );
      final packet = DatagramPacket(Uint8List(0), InternetAddress('127.0.0.1'), 1);
      final serialized = transformer.serializeDatagramPacket(packet);
      expect(serialized.length, 18);
      final decoded = UDPTransformer.deserializeToDatagramPacket(serialized)!;
      expect(decoded.data, isEmpty);
      expect(decoded.port, 1);
    });

    test('rejects oversized packet for serialization buffer', () {
      final transformer = UDPTransformer.localToNeo(
        _UnusedDatagramSocket.instance,
        SecureSocket(),
        '127.0.0.1',
        1,
      );
      final tooBig = DatagramPacket(Uint8List(65536), InternetAddress('::1'), 1);
      expect(
        () => transformer.serializeDatagramPacket(tooBig),
        throwsA(isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          'UDP packet too large for serialization buffer: 65566',
        )),
      );
    });

    test('malformed packets are dropped and optionally reported', () {
      final messages = <String?>[];
      void sink(String? message, Object? cause) => messages.add(message);

      Uint8List withHeader({
        int magic = 0xDEADBEEF,
        int dataLen = 0,
        int ipLen = 4,
        int? actualLength,
      }) {
        final length = actualLength ?? 18;
        final out = Uint8List(length);
        final view = ByteData.sublistView(out);
        view.setUint32(0, magic, Endian.big);
        view.setInt32(4, dataLen, Endian.big);
        view.setInt32(8, ipLen, Endian.big);
        return out;
      }

      expect(UDPTransformer.deserializeToDatagramPacket(null), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(Uint8List(10)), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(magic: 1)), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(dataLen: -1)), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(dataLen: 65536)), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(ipLen: 5)), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(dataLen: 2, actualLength: 18)), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(), debugEnabled: false), isNotNull);

      // Trigger diagnostics with debug enabled.
      final transformer = UDPTransformer.localToNeo(
        _UnusedDatagramSocket.instance,
        SecureSocket(),
        '127.0.0.1',
        1,
      );
      expect(transformer, isNotNull);
      expect(UDPTransformer.deserializeToDatagramPacket(Uint8List(10), debugEnabled: true, debugSink: sink), isNull);
      expect(UDPTransformer.deserializeToDatagramPacket(withHeader(magic: 1), debugEnabled: true, debugSink: sink),
          isNull);
      expect(
        UDPTransformer.deserializeToDatagramPacket(withHeader(dataLen: -1), debugEnabled: true, debugSink: sink),
        isNull,
      );
      expect(
        UDPTransformer.deserializeToDatagramPacket(withHeader(ipLen: 5), debugEnabled: true, debugSink: sink),
        isNull,
      );
      expect(
        UDPTransformer.deserializeToDatagramPacket(withHeader(dataLen: 2), debugEnabled: true, debugSink: sink),
        isNull,
      );
      expect(messages, contains('Serialized UDP packet is too short'));
      expect(messages, contains('Invalid magic number in serialized data'));
      expect(messages, contains('Invalid UDP data length: -1'));
      expect(messages, contains('Invalid IP address length: 5'));
      expect(messages, contains('Serialized UDP packet length mismatch'));

      // Throwing debug sink must not escape.
      expect(
        UDPTransformer.deserializeToDatagramPacket(
          Uint8List(10),
          debugEnabled: true,
          debugSink: (_, __) => throw StateError('sink failed'),
        ),
        isNull,
      );
    });
  });

  group('TCPTransformer', () {
    late _SecurePair secure;
    late _LocalTcpPair local;

    setUp(() async {
      secure = await _openSecurePair();
      local = await _LocalTcpPair.open();
    });

    tearDown(() async {
      await local.close();
      await secure.close();
    });

    test('forwards NEO -> LOCAL, reports traffic and handles EOF', () async {
      final traffic = <int>[];
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        false,
        debugEnabled: false,
        trafficSink: traffic.add,
      );
      final runFuture = transformer.run();

      final payload = List<int>.generate(16, (i) => i);
      await secure.client.sendBytes(payload);
      await _waitFor(() => local.received.length >= payload.length);
      expect(local.received.toBytes(), payload);

      await secure.client.sendBytes(null);
      await runFuture;
      await _waitFor(() => local.peerDone);
      expect(traffic, [payload.length]);
    });

    test('forwards LOCAL -> NEO and sends EOF on local close', () async {
      final traffic = <int>[];
      final transformer = TCPTransformer.localToNeo(
        local.connection,
        secure.client,
        false,
        debugEnabled: false,
        trafficSink: traffic.add,
      );
      final runFuture = transformer.run();

      local.peer.add([10, 20, 30]);
      await local.peer.flush();
      expect(await secure.server.receiveBytes(), [10, 20, 30]);
      expect(traffic, [3]);

      local.peer.destroy();
      expect(await secure.server.receiveBytes(), isNull);
      await runFuture;
    });

    test('strips Proxy Protocol v2 header when ppv2 is disabled', () async {
      final traffic = <int>[];
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        false,
        debugEnabled: false,
        trafficSink: traffic.add,
      );
      final runFuture = transformer.run();
      final payload = [0x41, 0x42, 0x43];
      final frame = Uint8List.fromList([..._ppv2Header(extra: 4), ...payload]);
      await secure.client.sendBytes(frame);
      await _waitFor(() => local.received.length >= payload.length);
      expect(local.received.toBytes(), payload);
      expect(traffic, [payload.length]);
      await secure.client.sendBytes(null);
      await runFuture;
    });

    test('passes Proxy Protocol v2 header through when ppv2 is enabled', () async {
      final traffic = <int>[];
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        true,
        debugEnabled: false,
        trafficSink: traffic.add,
      );
      final runFuture = transformer.run();
      final payload = [0x41, 0x42];
      final header = _ppv2Header(extra: 4);
      final frame = Uint8List.fromList([...header, ...payload]);
      await secure.client.sendBytes(frame);
      await _waitFor(() => local.received.length >= frame.length);
      expect(local.received.toBytes(), frame);
      expect(traffic, [frame.length]);
      await secure.client.sendBytes(null);
      await runFuture;
    });

    test('handles header split across frames', () async {
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        false,
        debugEnabled: false,
      );
      final runFuture = transformer.run();
      final header = _ppv2Header(extra: 4);
      await secure.client.sendBytes(header.sublist(0, 5));
      await secure.client.sendBytes(header.sublist(5));
      await secure.client.sendBytes([0x58]);
      await _waitFor(() => local.received.length >= 1);
      expect(local.received.toBytes(), [0x58]);
      await secure.client.sendBytes(null);
      await runFuture;
    });

    test('discards an incomplete Proxy Protocol v2 header at EOF', () async {
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        false,
        debugEnabled: false,
      );
      final runFuture = transformer.run();
      final header = _ppv2Header(extra: 4);
      await secure.client.sendBytes(header.sublist(0, 10));
      await secure.client.sendBytes(null);
      await runFuture;
      await _waitFor(() => local.peerDone);
      expect(local.received.length, 0);
    });

    test('passes partial non-signature data through at EOF', () async {
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        false,
        debugEnabled: false,
      );
      final runFuture = transformer.run();
      await secure.client.sendBytes([0x0D, 0x0A, 0x99]);
      await secure.client.sendBytes(null);
      await runFuture;
      await _waitFor(() => local.peerDone);
      expect(local.received.toBytes(), [0x0D, 0x0A, 0x99]);
    });

    test('callback exceptions are isolated from forwarding', () async {
      final transformer = TCPTransformer.neoToLocal(
        secure.server,
        local.connection,
        false,
        debugEnabled: true,
        debugSink: (_, __) => throw StateError('debug failed'),
        trafficSink: (_) => throw StateError('traffic failed'),
      );
      final runFuture = transformer.run();
      final payload = List<int>.generate(16, (i) => 7 + i);
      await secure.client.sendBytes(payload);
      await _waitFor(() => local.received.length >= payload.length);
      expect(local.received.toBytes(), payload);
      await secure.client.sendBytes(null);
      await runFuture;
    });
  });
}

/// Placeholder used only by serialization tests, which never call socket APIs.
class _UnusedDatagramSocket {
  static final RawDatagramSocket instance = _UnusedRawDatagramSocket();
}

class _UnusedRawDatagramSocket implements RawDatagramSocket {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
