import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

void main() {
  group('ProxyOperator parsing', () {
    test('empty configuration selects direct mode', () {
      final operator = ProxyOperator('remote.example', 'localhost', '', null);
      expect(operator.hasProxy(ProxyOperator.TO_NEO), isFalse);
      expect(operator.hasProxy(ProxyOperator.TO_LOCAL), isFalse);
    });

    test('accepts direct, socks and http formats', () {
      final direct = ProxyOperator('remote.example', 'localhost', 'direct->ignored:1', 'direct->localhost:2');
      expect(direct.hasProxy(ProxyOperator.TO_NEO), isFalse);
      expect(direct.hasProxy(ProxyOperator.TO_LOCAL), isFalse);

      final socks = ProxyOperator(
        'remote.example',
        'localhost',
        'socks->127.0.0.1:1080',
        'socks->[::1]:1081@user;pass',
      );
      expect(socks.hasProxy(ProxyOperator.TO_NEO), isTrue);
      expect(socks.hasProxy(ProxyOperator.TO_LOCAL), isTrue);

      final http = ProxyOperator(
        'remote.example',
        'localhost',
        'http->proxy.example:8080@u;p',
        'http->proxy.example:8080',
      );
      expect(http.hasProxy(ProxyOperator.TO_NEO), isTrue);
      expect(http.hasProxy(ProxyOperator.TO_LOCAL), isTrue);
    });

    test('reports documented format errors', () {
      void expectError(String? toNeo, String? toLocal, String message) {
        expect(
          () => ProxyOperator('remote', 'local', toNeo, toLocal),
          throwsA(isA<ArgumentError>().having((e) => e.message, 'message', message)),
          reason: '$toNeo / $toLocal',
        );
      }

      expectError('bogus', '', 'Invalid proxy format. Expected type->host:port[@user;password].');
      expectError('socks->', '', 'Invalid proxy format. Expected type->host:port[@user;password].');
      expectError('ftp->127.0.0.1:21', '', 'Unsupported proxy type: ftp');
      expectError('socks->127.0.0.1:1080@user', '', 'Invalid proxy authentication format. Expected user;password.');
      expectError('socks->127.0.0.1:1080@;pass', '', 'Invalid proxy authentication format. Expected user;password.');
      expectError('socks->', '', 'Invalid proxy format. Expected type->host:port[@user;password].');
      expectError('socks->  ', '', 'Invalid proxy format. Expected type->host:port[@user;password].');
      expectError('socks->127.0.0.1', '', 'Invalid proxy address: 127.0.0.1');
      expectError('socks->:1080', '', 'Invalid proxy address: :1080');
      expectError('socks->[::1:1080', '', 'Invalid IPv6 proxy address: [::1:1080');
      expectError('socks->[::1]', '', 'Invalid IPv6 proxy address: [::1]');
      expectError('socks->127.0.0.1:abc', '', 'Proxy port must be an integer.');
      expectError('socks->127.0.0.1:0', '', 'Proxy port must be between 1 and 65535.');
      expectError('socks->127.0.0.1:70000', '', 'Proxy port must be between 1 and 65535.');
    });
  });

  group('SOCKS5 proxy handshake', () {
    test('connects without authentication and forwards data', () async {
      final proxy = await _MockSocks5Server.start(requireAuth: false);
      addTearDown(proxy.close);
      final operator = ProxyOperator(
        'remote.example',
        'localhost',
        'socks->127.0.0.1:${proxy.port}',
        '',
      );
      final connection = await operator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000);
      try {
        expect(proxy.requestedTarget, 'remote.example:44801');
        expect(proxy.sawAuth, isFalse);
        await connection.writeAll([1, 2, 3, 4]);
        expect(await connection.readExact(4, timeoutMillis: 2000), [1, 2, 3, 4]);
      } finally {
        await connection.close();
      }
    });

    test('performs username/password authentication', () async {
      final proxy = await _MockSocks5Server.start(requireAuth: true, expectedUser: 'alice', expectedPass: 's3cret');
      addTearDown(proxy.close);
      final operator = ProxyOperator(
        '203.0.113.7',
        'localhost',
        'socks->127.0.0.1:${proxy.port}@alice;s3cret',
        '',
      );
      final connection = await operator.getHandledConnection(ProxyOperator.TO_NEO, 9000, 2000);
      try {
        expect(proxy.sawAuth, isTrue);
        expect(proxy.requestedTarget, '203.0.113.7:9000');
        await connection.writeAll([9, 8]);
        expect(await connection.readExact(2, timeoutMillis: 2000), [9, 8]);
      } finally {
        await connection.close();
      }
    });

    test('maps authentication and connect failures', () async {
      final rejecting = await _MockSocks5Server.start(requireAuth: true, rejectAuth: true);
      addTearDown(rejecting.close);
      final authOperator = ProxyOperator(
        'remote.example',
        'localhost',
        'socks->127.0.0.1:${rejecting.port}@u;p',
        '',
      );
      await expectLater(
        authOperator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'SOCKS5 username/password authentication failed.',
        )),
      );

      final failing = await _MockSocks5Server.start(requireAuth: false, connectStatus: 5);
      addTearDown(failing.close);
      final connectOperator = ProxyOperator(
        'remote.example',
        'localhost',
        'socks->127.0.0.1:${failing.port}',
        '',
      );
      await expectLater(
        connectOperator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'SOCKS5 connect failed with status: 5',
        )),
      );
    });

    test('rejects unsupported auth method and closed proxy', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) async {
        socket.listen((data) {
          if (data.isNotEmpty && data[0] == 5) {
            socket.add([5, 0x7F]);
          }
        }, onError: (_) {});
      });
      final operator = ProxyOperator(
        'remote.example',
        'localhost',
        'socks->127.0.0.1:${server.port}',
        '',
      );
      await expectLater(
        operator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Unsupported SOCKS5 authentication method: 127',
        )),
      );

      final closer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(closer.close);
      closer.listen((socket) => socket.destroy());
      final closingOperator = ProxyOperator(
        'remote.example',
        'localhost',
        'socks->127.0.0.1:${closer.port}',
        '',
      );
      await expectLater(
        closingOperator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Proxy closed the connection during handshake.',
        )),
      );
    });
  });

  group('HTTP CONNECT proxy handshake', () {
    test('connects and forwards data', () async {
      final proxy = await _MockHttpProxyServer.start();
      addTearDown(proxy.close);
      final operator = ProxyOperator(
        'remote.example',
        'localhost',
        'http->127.0.0.1:${proxy.port}@user;pass',
        '',
      );
      final connection = await operator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000);
      try {
        expect(proxy.requestLine, 'CONNECT remote.example:44801 HTTP/1.1');
        expect(proxy.authorization, 'Basic ${base64.encode(utf8.encode('user:pass'))}');
        await connection.writeAll([5, 6, 7]);
        expect(await connection.readExact(3, timeoutMillis: 2000), [5, 6, 7]);
      } finally {
        await connection.close();
      }
    });

    test('maps non-200 response and invalid response line', () async {
      final failing = await _MockHttpProxyServer.start(statusLine: 'HTTP/1.1 407 Proxy Authentication Required');
      addTearDown(failing.close);
      final operator = ProxyOperator(
        'remote.example',
        'localhost',
        'http->127.0.0.1:${failing.port}',
        '',
      );
      await expectLater(
        operator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'HTTP proxy CONNECT failed: HTTP/1.1 407 Proxy Authentication Required',
        )),
      );

      final invalid = await _MockHttpProxyServer.start(statusLine: 'NOT-HTTP 200 OK');
      addTearDown(invalid.close);
      final invalidOperator = ProxyOperator(
        'remote.example',
        'localhost',
        'http->127.0.0.1:${invalid.port}',
        '',
      );
      await expectLater(
        invalidOperator.getHandledConnection(ProxyOperator.TO_NEO, 44801, 2000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Invalid HTTP proxy response: NOT-HTTP 200 OK',
        )),
      );
    });

    test('getHandledSecureSocket wraps the proxy connection', () async {
      final proxy = await _MockHttpProxyServer.start();
      addTearDown(proxy.close);
      final operator = ProxyOperator(
        'remote.example',
        'localhost',
        '',
        'http->127.0.0.1:${proxy.port}',
      );
      final secure = await operator.getHandledSecureSocket(ProxyOperator.TO_LOCAL, 25565, 2000);
      expect(secure.isConnected, isTrue);
      expect(proxy.requestLine, 'CONNECT localhost:25565 HTTP/1.1');
      await secure.close();
    });
  });
}

class _MockSocks5Server {
  final ServerSocket server;
  final bool requireAuth;
  final bool rejectAuth;
  final int connectStatus;
  final String? expectedUser;
  final String? expectedPass;
  final List<Socket> sockets = <Socket>[];
  String? requestedTarget;
  bool sawAuth = false;

  _MockSocks5Server(
    this.server, {
    required this.requireAuth,
    required this.rejectAuth,
    required this.connectStatus,
    this.expectedUser,
    this.expectedPass,
  }) {
    server.listen(_handle);
  }

  int get port => server.port;

  static Future<_MockSocks5Server> start({
    bool requireAuth = false,
    bool rejectAuth = false,
    int connectStatus = 0,
    String? expectedUser,
    String? expectedPass,
  }) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _MockSocks5Server(
      server,
      requireAuth: requireAuth,
      rejectAuth: rejectAuth,
      connectStatus: connectStatus,
      expectedUser: expectedUser,
      expectedPass: expectedPass,
    );
  }

  void _handle(Socket socket) {
    sockets.add(socket);
    final buffer = <int>[];
    var stage = 0; // 0 greeting, 1 auth, 2 connect, 3 relay
    socket.listen((data) {
      if (stage == 3) {
        socket.add(data);
        return;
      }
      buffer.addAll(data);
      while (true) {
        if (stage == 0) {
          if (buffer.length < 2) return;
          final count = buffer[1];
          if (buffer.length < 2 + count) return;
          final methods = buffer.sublist(2, 2 + count);
          buffer.removeRange(0, 2 + count);
          if (requireAuth && methods.contains(2)) {
            stage = 1;
            socket.add([5, 2]);
          } else if (!requireAuth && methods.contains(0)) {
            stage = 2;
            socket.add([5, 0]);
          } else {
            socket.add([5, 0xFF]);
            socket.destroy();
            return;
          }
        } else if (stage == 1) {
          if (buffer.length < 2) return;
          final userLen = buffer[1];
          if (buffer.length < 2 + userLen + 1) return;
          final passLen = buffer[2 + userLen];
          if (buffer.length < 2 + userLen + 1 + passLen) return;
          final user = utf8.decode(buffer.sublist(2, 2 + userLen));
          final pass = utf8.decode(buffer.sublist(2 + userLen + 1, 2 + userLen + 1 + passLen));
          buffer.removeRange(0, 2 + userLen + 1 + passLen);
          sawAuth = true;
          final ok = !rejectAuth &&
              (expectedUser == null || expectedUser == user) &&
              (expectedPass == null || expectedPass == pass);
          if (!ok) {
            socket.add([1, 1]);
            socket.destroy();
            return;
          }
          stage = 2;
          socket.add([1, 0]);
        } else if (stage == 2) {
          if (buffer.length < 4) return;
          final atyp = buffer[3];
          String host;
          int offset;
          if (atyp == 1) {
            if (buffer.length < 4 + 4 + 2) return;
            host = buffer.sublist(4, 8).join('.');
            offset = 8;
          } else if (atyp == 3) {
            if (buffer.length < 5) return;
            final len = buffer[4];
            if (buffer.length < 5 + len + 2) return;
            host = utf8.decode(buffer.sublist(5, 5 + len));
            offset = 5 + len;
          } else if (atyp == 4) {
            if (buffer.length < 4 + 16 + 2) return;
            final raw = Uint8List.fromList(buffer.sublist(4, 20));
            host = InternetAddress.fromRawAddress(raw).address;
            offset = 20;
          } else {
            socket.destroy();
            return;
          }
          final port = (buffer[offset] << 8) | buffer[offset + 1];
          requestedTarget = '$host:$port';
          buffer.removeRange(0, offset + 2);
          if (connectStatus != 0) {
            socket.add([5, connectStatus, 0, 1, 0, 0, 0, 0, 0, 0]);
            socket.destroy();
            return;
          }
          socket.add([5, 0, 0, 1, 127, 0, 0, 1, 0, 0]);
          stage = 3;
          if (buffer.isNotEmpty) {
            socket.add(buffer);
            buffer.clear();
          }
          return;
        }
      }
    }, onError: (_) {});
  }

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}

class _MockHttpProxyServer {
  final ServerSocket server;
  final String statusLine;
  final List<Socket> sockets = <Socket>[];
  String? requestLine;
  String? authorization;

  _MockHttpProxyServer(this.server, this.statusLine) {
    server.listen(_handle);
  }

  int get port => server.port;

  static Future<_MockHttpProxyServer> start({String statusLine = 'HTTP/1.1 200 Connection Established'}) async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    return _MockHttpProxyServer(server, statusLine);
  }

  void _handle(Socket socket) {
    sockets.add(socket);
    final buffer = <int>[];
    var connected = false;
    socket.listen((data) {
      if (connected) {
        socket.add(data);
        return;
      }
      buffer.addAll(data);
      final marker = '\r\n\r\n'.codeUnits;
      var end = -1;
      for (var i = 0; i + 4 <= buffer.length; i++) {
        if (buffer[i] == marker[0] &&
            buffer[i + 1] == marker[1] &&
            buffer[i + 2] == marker[2] &&
            buffer[i + 3] == marker[3]) {
          end = i + 4;
          break;
        }
      }
      if (end < 0) return;
      final header = utf8.decode(buffer.sublist(0, end));
      final rest = buffer.sublist(end);
      buffer.clear();
      for (final line in header.split('\r\n')) {
        if (line.startsWith('CONNECT ')) {
          requestLine = line;
        } else if (line.toLowerCase().startsWith('proxy-authorization:')) {
          authorization = line.substring(line.indexOf(':') + 1).trim();
        }
      }
      connected = true;
      socket.add(utf8.encode('$statusLine\r\n\r\n'));
      if (statusLine.contains(' 200 ') && rest.isNotEmpty) {
        socket.add(rest);
      }
    }, onError: (_) {});
  }

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}
