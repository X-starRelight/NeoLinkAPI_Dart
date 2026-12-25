import 'dart:async';
import 'dart:io';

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

class _Pair {
  final SecureServerSocket server;
  final SecureSocket client;
  final SecureSocket peer;

  _Pair(this.server, this.client, this.peer);

  Future<void> close() async {
    await client.close();
    await peer.close();
    await server.close();
  }
}

Future<_Pair> _openPair() async {
  final server = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
  final acceptFuture = server.accept();
  final client = await SecureSocket.connect('127.0.0.1', server.localPort);
  final peer = await acceptFuture;
  final results = await Future.wait<Object?>([client.sendStr('ready'), peer.receiveStr()]);
  expect(results[1], 'ready');
  return _Pair(server, client, peer);
}

class _FailingSocket implements SecureSocket {
  int closeCalls = 0;

  @override
  bool get isClosed => false;

  @override
  Future<int> sendStr(String? message) async {
    throw NeoLinkIOException('send failed');
  }

  @override
  Future<void> close() async {
    closeCalls++;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  group('CheckAliveThread', () {
    test('validates heartbeat delay', () {
      expect(
        () => CheckAliveThread(() => null, () => 0, 0, (_, __) {}),
        throwsArgumentError,
      );
      expect(
        () => CheckAliveThread(() => null, () => 0, -5, (_, __) {}),
        throwsArgumentError,
      );
    });

    test('sends PING after the idle threshold', () async {
      final pair = await _openPair();
      addTearDown(pair.close);
      final errors = <String>[];
      final thread = CheckAliveThread(
        () => pair.client,
        () => 0,
        30,
        (message, cause) => errors.add(message),
        debugEnabled: false,
      );
      thread.startThread();
      expect(thread.isRunning, isTrue);
      expect(await pair.peer.receiveStr(2000), 'PING');
      await thread.stopThread();
      expect(thread.isRunning, isFalse);
      expect(errors, isEmpty);
    });

    test('does not send PING while data was received recently', () async {
      final pair = await _openPair();
      addTearDown(pair.close);
      final errors = <String>[];
      final thread = CheckAliveThread(
        () => pair.client,
        () => DateTime.now().millisecondsSinceEpoch,
        25,
        (message, cause) => errors.add(message),
        debugEnabled: false,
      );
      thread.startThread();
      await Future<void>.delayed(const Duration(milliseconds: 150));
      await expectLater(pair.peer.receiveStr(120), throwsA(isA<NeoLinkTimeoutException>()));
      await thread.stopThread();
      expect(errors, isEmpty);
    });

    test('reports an error after five consecutive send failures and closes the socket', () async {
      final socket = _FailingSocket();
      final errorMessage = Completer<String>();
      final errorCause = Completer<Object?>();
      final thread = CheckAliveThread(
        () => socket,
        () => 0,
        20,
        (message, cause) {
          if (!errorMessage.isCompleted) {
            errorMessage.complete(message);
            errorCause.complete(cause);
          }
        },
        debugEnabled: false,
      );
      thread.startThread();
      expect(
        await errorMessage.future.timeout(const Duration(seconds: 3)),
        'NeoProxyServer heartbeat failed.',
      );
      expect(await errorCause.future, isA<NeoLinkIOException>());
      expect((await errorCause.future as NeoLinkIOException).message, 'send failed');
      expect(socket.closeCalls, 1);
      await _waitFor(() => !thread.isRunning);
      await thread.stopThread();
    });

    test('stops quietly when the hook socket is unavailable', () async {
      final errors = <String>[];
      final thread = CheckAliveThread(
        () => null,
        () => 0,
        20,
        (message, cause) => errors.add(message),
        debugEnabled: false,
      );
      thread.startThread();
      await _waitFor(() => !thread.isRunning);
      expect(errors, isEmpty);
      await thread.stopThread();
      expect(thread.isRunning, isFalse);
    });

    test('stopThread is a no-op before start', () async {
      final thread = CheckAliveThread(() => null, () => 0, 1000, (_, __) {});
      expect(thread.isRunning, isFalse);
      await thread.stopThread();
      expect(thread.isRunning, isFalse);
    });
  });
}
