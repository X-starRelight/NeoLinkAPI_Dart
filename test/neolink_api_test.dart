import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

Future<void> _waitFor(bool Function() condition, {Duration timeout = const Duration(seconds: 5)}) async {
  final deadline = DateTime.now().add(timeout);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Condition not met within $timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> _hold(SecureSocket socket) async {
  try {
    while (await socket.receiveStr(5000) != null) {}
  } catch (_) {}
}

/// Local mock NPS exposing a hook listener and a transfer listener.
class _MockNps {
  final SecureServerSocket hookServer;
  final SecureServerSocket transferServer;
  final Future<void> Function(SecureSocket socket) onHook;
  final Future<void> Function(SecureSocket socket)? onTransfer;
  final List<SecureSocket> _sockets = <SecureSocket>[];
  final List<Object> errors = <Object>[];
  bool _closed = false;

  _MockNps._(this.hookServer, this.transferServer, this.onHook, this.onTransfer) {
    _acceptLoop(hookServer, onHook);
    _acceptLoop(transferServer, onTransfer);
  }

  static Future<_MockNps> start({
    required Future<void> Function(SecureSocket socket) onHook,
    Future<void> Function(SecureSocket socket)? onTransfer,
  }) async {
    final hookServer = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
    final transferServer = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
    return _MockNps._(hookServer, transferServer, onHook, onTransfer);
  }

  int get hookPort => hookServer.localPort;

  int get transferPort => transferServer.localPort;

  NeoLinkCfg cfg({
    int localPort = 25565,
    String key = 'key',
    bool tcp = true,
    bool udp = true,
    bool debug = false,
    String language = NeoLinkCfg.ZH_CH,
    String clientVersion = '7.2.4',
    int heartBeatPacketDelay = 60000,
  }) {
    return NeoLinkCfg('127.0.0.1', hookPort, transferPort, key, localPort)
      ..tcpEnabled = tcp
      ..udpEnabled = udp
      ..debugMsg = debug
      ..language = language
      ..clientVersion = clientVersion
      ..heartBeatPacketDelay = heartBeatPacketDelay;
  }

  void _acceptLoop(SecureServerSocket server, Future<void> Function(SecureSocket socket)? handler) {
    unawaited(() async {
      while (!_closed) {
        final SecureSocket socket;
        try {
          socket = await server.accept();
        } catch (_) {
          break;
        }
        _sockets.add(socket);
        if (handler == null) continue;
        unawaited(() async {
          try {
            await handler(socket);
          } catch (e) {
            if (!_closed) errors.add(e);
          }
        }());
      }
    }());
  }

  Future<void> close() async {
    _closed = true;
    for (final socket in _sockets) {
      try {
        await socket.close();
      } catch (_) {}
    }
    await hookServer.close();
    await transferServer.close();
  }
}

class _LocalTcpEchoServer {
  final ServerSocket server;
  final List<Socket> sockets = <Socket>[];
  final BytesBuilder received = BytesBuilder();
  int accepted = 0;

  _LocalTcpEchoServer(this.server) {
    server.listen((socket) {
      accepted++;
      sockets.add(socket);
      socket.listen((data) {
        received.add(data);
        socket.add(data);
      }, onDone: socket.destroy, onError: (_) {
        socket.destroy();
      });
    });
  }

  static Future<_LocalTcpEchoServer> start() async =>
      _LocalTcpEchoServer(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  int get port => server.port;

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await server.close();
  }
}

class _LocalUdpEchoServer {
  final RawDatagramSocket socket;
  final List<int> received = <int>[];

  _LocalUdpEchoServer(this.socket) {
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = socket.receive()) != null) {
        final data = datagram!.data;
        received.addAll(data);
        socket.send(data, datagram.address, datagram.port);
      }
    });
  }

  static Future<_LocalUdpEchoServer> start() async =>
      _LocalUdpEchoServer(await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0));

  int get port => socket.port;

  void close() => socket.close();
}

String _updateClientType() => Platform.isWindows ? 'exe' : 'jar';

void main() {
  group('NeoLinkAPI lifecycle', () {
    test('handshake, state transitions, tun address and server messages are observable', () async {
      final serverMessages = <String>[];
      final states = <NeoLinkState>[];
      String? receivedHandshake;
      final messagesDone = Completer<void>();

      final nps = await _MockNps.start(onHook: (socket) async {
        receivedHandshake = await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await socket.sendStr(':>45678');
        await socket.sendStr('Use the address: tunnel.example.test:45678 to start up connections.');
        await socket.sendStr('traffic warning from server');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final cfg = nps.cfg();
      final api = NeoLinkAPI(cfg)
        ..onStateChanged = states.add
        ..onServerMessage = ((message) {
          serverMessages.add(message);
          if (serverMessages.length >= 2 && !messagesDone.isCompleted) {
            messagesDone.complete();
          }
        });

      var tunAddrResolved = false;
      final tunAddrFuture = api.getTunAddr().then((value) {
        tunAddrResolved = true;
        return value;
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(tunAddrResolved, isFalse, reason: 'getTunAddr must block before NPS announces an address.');

      final startFuture = api.start();
      await messagesDone.future.timeout(const Duration(seconds: 5));
      await _waitFor(() => api.state == NeoLinkState.running && api.isActive);

      expect(receivedHandshake, 'zh;7.2.4;key;TU');
      expect(states, [NeoLinkState.starting, NeoLinkState.running]);
      expect(serverMessages, [
        'Use the address: tunnel.example.test:45678 to start up connections.',
        'traffic warning from server',
      ]);
      expect(api.hookSocket, isNotNull);
      expect(api.hookSocket!.isConnected, isTrue);
      expect(api.updateUrl, isNull);
      expect(await tunAddrFuture.timeout(const Duration(seconds: 3)), 'tunnel.example.test:45678');
      expect(await api.getTunAddr(), 'tunnel.example.test:45678');
      var startCompleted = false;
      unawaited(startFuture.then((_) => startCompleted = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(startCompleted, isFalse, reason: 'start() must block while the tunnel is active.');

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
      expect(api.isActive, isFalse);
      expect(api.state, NeoLinkState.stopped);
      expect(api.hookSocket, isNull);
      expect(states, [NeoLinkState.starting, NeoLinkState.running, NeoLinkState.stopping, NeoLinkState.stopped]);
      expect(nps.errors, isEmpty);
    });

    test('handshake uses configured language, version and protocol flags', () async {
      String? receivedHandshake;
      final nps = await _MockNps.start(onHook: (socket) async {
        receivedHandshake = await socket.receiveStr(3000);
        await socket.sendStr('服务器连接成功');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final cfg = nps.cfg(language: NeoLinkCfg.EN_US, clientVersion: '0.0.1-test', tcp: false, udp: false);
      final api = NeoLinkAPI(cfg);
      final startFuture = api.start();
      await _waitFor(() => api.state == NeoLinkState.running);
      expect(receivedHandshake, 'en;0.0.1-test;key;');

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
      expect(nps.errors, isEmpty);
    });

    test('close allows restarting the same instance', () async {
      final handshakes = <String?>[];
      final nps = await _MockNps.start(onHook: (socket) async {
        final handshake = await socket.receiveStr(3000);
        handshakes.add(handshake);
        await socket.sendStr('Connection build up successfully');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg());
      final firstStart = api.start();
      await _waitFor(() => api.state == NeoLinkState.running && api.isActive);
      var firstCompleted = false;
      unawaited(firstStart.then((_) => firstCompleted = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(firstCompleted, isFalse);
      await api.close();
      await firstStart.timeout(const Duration(seconds: 3));
      expect(api.isActive, isFalse);
      expect(api.state, NeoLinkState.stopped);

      final secondStart = api.start();
      await _waitFor(() => api.state == NeoLinkState.running && api.isActive);
      var secondCompleted = false;
      unawaited(secondStart.then((_) => secondCompleted = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(secondCompleted, isFalse);
      await api.close();
      await secondStart.timeout(const Duration(seconds: 3));
      expect(api.isActive, isFalse);
      expect(handshakes, ['zh;7.2.4;key;TU', 'zh;7.2.4;key;TU']);
      expect(nps.errors, isEmpty);
    });

    test('getTunAddr returns the latest address after restart', () async {
      var connections = 0;
      final nps = await _MockNps.start(onHook: (socket) async {
        connections++;
        final index = connections;
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        if (index == 1) {
          await socket.sendStr('Use the address: first.example.test:10001 to start up connections.');
        } else {
          await Future<void>.delayed(const Duration(milliseconds: 300));
          await socket.sendStr('Use the address: second.example.test:10002 to start up connections.');
        }
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg());
      final firstStart = api.start();
      expect(await api.getTunAddr().timeout(const Duration(seconds: 3)), 'first.example.test:10001');
      await api.close();
      await firstStart.timeout(const Duration(seconds: 3));

      final secondStart = api.start();
      var secondTunAddrDone = false;
      final secondTunAddr = api.getTunAddr().then((value) {
        secondTunAddrDone = true;
        return value;
      });
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(secondTunAddrDone, isFalse, reason: 'getTunAddr() must wait for the restarted tunnel address.');
      expect(await secondTunAddr.timeout(const Duration(seconds: 3)), 'second.example.test:10002');

      await api.close();
      await secondStart.timeout(const Duration(seconds: 3));
      expect(nps.errors, isEmpty);
    });

    test('start timeout override and default timeout are reported to the debug sink', () async {
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final messages = <String>[];
      final customCfg = nps.cfg(debug: true);
      final customApi = NeoLinkAPI(customCfg)..debugSink = (message, cause) {
          if (message != null) messages.add(message);
        };
      final customStart = customApi.start(1234);
      await _waitFor(() => customApi.state == NeoLinkState.running);
      expect(
        messages.any((m) => m.contains('connectToNpsTimeoutMs=1234') && m.contains('connectToLocalTimeoutMs=1000')),
        isTrue,
      );
      await customApi.close();
      await customStart.timeout(const Duration(seconds: 3));

      final defaultMessages = <String>[];
      final defaultApi = NeoLinkAPI(nps.cfg(debug: true))..debugSink = (message, cause) {
          if (message != null) defaultMessages.add(message);
        };
      final defaultStart = defaultApi.start();
      await _waitFor(() => defaultApi.state == NeoLinkState.running);
      expect(
        defaultMessages.any(
          (m) => m.contains('connectToNpsTimeoutMs=1000') && m.contains('connectToLocalTimeoutMs=1000'),
        ),
        isTrue,
      );
      await defaultApi.close();
      await defaultStart.timeout(const Duration(seconds: 3));
    });

    test('close during startup cancels startup and leaves the instance reusable', () async {
      var connections = 0;
      final firstHookAccepted = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        connections++;
        if (connections == 1) {
          // Read the handshake but never answer so the API stays in STARTING.
          await socket.receiveStr(3000);
          if (!firstHookAccepted.isCompleted) firstHookAccepted.complete();
          await _hold(socket);
          return;
        }
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg());
      final startFuture = api.start();
      final startExpectation = expectLater(startFuture, throwsA(isA<IOException>()));
      await firstHookAccepted.future.timeout(const Duration(seconds: 3));
      expect(api.state, NeoLinkState.starting);

      await api.close().timeout(const Duration(seconds: 3));
      await startExpectation;
      expect(api.state, NeoLinkState.stopped);
      expect(api.isActive, isFalse);

      final restarted = api.start();
      await _waitFor(() => api.state == NeoLinkState.running);
      await api.close();
      await restarted.timeout(const Duration(seconds: 3));
    });
  });

  group('NeoLinkAPI startup failures', () {
    Future<Object?> startAgainstResponse(String? response, {bool closeWithoutSending = false}) async {
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        if (closeWithoutSending) {
          await socket.close();
          return;
        }
        await socket.sendStr(response!);
        await _hold(socket);
      });
      addTearDown(nps.close);
      final api = NeoLinkAPI(nps.cfg());
      Object? thrown;
      try {
        await api.start().timeout(const Duration(seconds: 5));
      } catch (e) {
        thrown = e;
      }
      expect(api.state, NeoLinkState.stopped);
      expect(api.isActive, isFalse);
      expect(nps.errors, isEmpty);
      return thrown;
    }

    test('maps structured rejection responses', () async {
      final cases = <String, Matcher>{
        'Access denied , force exiting...': isA<UnRecognizedKeyException>(),
        '密钥错误，强制退出。。。': isA<UnRecognizedKeyException>(),
        'Key key are out of date.': isA<OutDatedKeyException>(),
        '这个密钥 key 已经过期了。': isA<OutDatedKeyException>(),
        'This key have no network flow left ! Force exiting...': isA<NoMoreNetworkFlowException>(),
        'exitNoFlow': isA<NoMoreNetworkFlowException>(),
        'Connection rejected: Port occupied by another node or limit reached.': isA<PortOccupiedException>(),
        'This port is already in use. Please try with a different node.': isA<NoMorePortException>(),
        '这个端口已经被占用了，请你更换节点重试。': isA<NoMorePortException>(),
      };
      for (final entry in cases.entries) {
        final thrown = await startAgainstResponse(entry.key);
        expect(thrown, entry.value, reason: entry.key);
      }
    });

    test('maps empty, unknown and abruptly closed handshake responses', () async {
      final empty = await startAgainstResponse('');
      expect(empty, isA<NeoLinkIOException>());
      expect((empty! as NeoLinkIOException).message, 'NeoProxyServer returned an empty startup response.');

      final unknown = await startAgainstResponse('hello');
      expect(unknown, isA<NeoLinkIOException>());
      expect((unknown! as NeoLinkIOException).message, 'NeoProxyServer rejected the tunnel startup: hello');

      final closed = await startAgainstResponse(null, closeWithoutSending: true);
      expect(closed, isA<NeoLinkEOFException>());
      expect((closed! as NeoLinkIOException).message, 'Connection closed by peer');
    });

    test('connection failure surfaces a NeoLinkIOException', () async {
      final unused = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = unused.port;
      await unused.close();
      final cfg = NeoLinkCfg('127.0.0.1', port, port, 'key', 25565)
        ..tcpEnabled = false
        ..udpEnabled = false;
      final api = NeoLinkAPI(cfg);
      Object? thrown;
      try {
        await api.start(500).timeout(const Duration(seconds: 5));
      } catch (e) {
        thrown = e;
      }
      expect(thrown, isA<NeoLinkIOException>());
      expect(api.state, NeoLinkState.stopped);
    });
  });

  group('NeoLinkAPI runtime failures', () {
    test('runtime disconnect emits error and fails before stopped', () async {
      final errorMessages = <String>[];
      final errorCauses = <Object?>[];
      final states = <NeoLinkState>[];
      final errorReceived = Completer<void>();
      final mayClose = Completer<void>();

      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await mayClose.future.timeout(const Duration(seconds: 5), onTimeout: () {});
        await socket.close();
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg())
        ..onStateChanged = states.add
        ..onError = ((message, cause) {
          errorMessages.add(message);
          errorCauses.add(cause);
          if (!errorReceived.isCompleted) errorReceived.complete();
        });

      final startFuture = api.start();
      final startExpectation = expectLater(startFuture, throwsA(isA<IOException>()));
      await _waitFor(() => api.state == NeoLinkState.running);
      mayClose.complete();

      await errorReceived.future.timeout(const Duration(seconds: 3));
      await startExpectation;
      expect(errorMessages, ['NeoLinkAPI 隧道异常停止。']);
      expect(errorCauses.single, isA<NeoLinkIOException>());
      expect((errorCauses.single! as NeoLinkIOException).message, 'Connection closed by peer');
      expect(states.contains(NeoLinkState.failed), isTrue);
      expect(states.indexOf(NeoLinkState.failed), lessThan(states.indexOf(NeoLinkState.stopped)));
      expect(api.state, NeoLinkState.stopped);
      expect(api.isActive, isFalse);
    });

    test('outdated key text followed by exit maps to OutDatedKeyException', () async {
      final errors = <Object?>[];
      final errorReceived = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await socket.sendStr('Key key are out of date.');
        await socket.sendStr(':>exit');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg())..onError = ((message, cause) {
          errors.add(cause);
          if (!errorReceived.isCompleted) errorReceived.complete();
        });
      final startFuture = api.start();
      await expectLater(startFuture, throwsA(isA<OutDatedKeyException>()));
      await errorReceived.future.timeout(const Duration(seconds: 3));
      expect(errors.single, isA<OutDatedKeyException>());
      expect(api.state, NeoLinkState.stopped);
    });

    test('exitNoFlow emits NoMoreNetworkFlowException and closes', () async {
      final errors = <String>[];
      final causes = <Object?>[];
      final errorReceived = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await socket.sendStr(':>exitNoFlow');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg())..onError = ((message, cause) {
          errors.add(message);
          causes.add(cause);
          if (!errorReceived.isCompleted) errorReceived.complete();
        });
      final startFuture = api.start();
      await expectLater(startFuture, throwsA(isA<NoMoreNetworkFlowException>()));
      await errorReceived.future.timeout(const Duration(seconds: 3));
      expect(errors, [
        NoMoreNetworkFlowException().message,
        NoMoreNetworkFlowException().message,
      ]);
      expect(causes, everyElement(isA<NoMoreNetworkFlowException>()));
      expect(api.state, NeoLinkState.stopped);
    });

    test('plain exit maps to a generic tunnel shutdown exception', () async {
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await socket.sendStr(':>exit');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg());
      await expectLater(
        api.start(),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'NeoProxyServer returned an empty startup response.',
        )),
      );
      expect(api.state, NeoLinkState.stopped);
    });

    test('unsupported version decision controls handshake reply', () async {
      String? handshake;
      String? updateReply;
      String? updateType;
      String? decisionInput;
      final serverDone = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        handshake = await socket.receiveStr(3000);
        const response = 'Unsupported version ! It should be :6.0.1|6.0.2';
        await socket.sendStr(response);
        updateReply = await socket.receiveStr(3000);
        updateType = await socket.receiveStr(3000);
        await socket.sendStr('https://download.example.test/neolink');
        if (!serverDone.isCompleted) serverDone.complete();
      });
      addTearDown(nps.close);

      final cfg = nps.cfg(language: NeoLinkCfg.EN_US, clientVersion: '0.0.1-test', tcp: false, udp: false);
      final api = NeoLinkAPI(cfg)..unsupportedVersionDecision = (response) {
          decisionInput = response;
          return true;
        };
      await expectLater(api.start(), throwsA(isA<UnsupportedVersionException>()));
      await serverDone.future.timeout(const Duration(seconds: 3));
      expect(handshake, 'en;0.0.1-test;key;');
      expect(decisionInput, 'Unsupported version ! It should be :6.0.1|6.0.2');
      expect(updateReply, 'true');
      expect(updateType, _updateClientType());
      expect(api.updateUrl, 'https://download.example.test/neolink');
      expect(api.state, NeoLinkState.stopped);
      expect(nps.errors, isEmpty);
    });

    test('unsupported version decision false replies false and leaves updateUrl null', () async {
      String? updateReply;
      final replyReceived = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Unsupported version ! It should be :6.0.1|6.0.2');
        updateReply = await socket.receiveStr(3000);
        if (!replyReceived.isCompleted) replyReceived.complete();
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(language: NeoLinkCfg.EN_US, tcp: false, udp: false))
        ..unsupportedVersionDecision = (_) => false;
      await expectLater(api.start(), throwsA(isA<UnsupportedVersionException>()));
      await replyReceived.future.timeout(const Duration(seconds: 3));
      expect(updateReply, 'false');
      expect(api.updateUrl, isNull);
      expect(api.state, NeoLinkState.stopped);
      expect(nps.errors, isEmpty);
    });

    test('heartbeat sends PING to the server after the idle threshold', () async {
      final pingReceived = Completer<String?>();
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        final next = await socket.receiveStr(5000);
        if (!pingReceived.isCompleted) pingReceived.complete(next);
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(heartBeatPacketDelay: 50));
      final startFuture = api.start();
      expect(await pingReceived.future.timeout(const Duration(seconds: 5)), 'PING');
      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
    });

    test('callback failures are isolated and reported to the debug sink', () async {
      final debugCauses = <Object?>[];
      final debugReceived = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(debug: true))
        ..onStateChanged = ((_) => throw StateError('state callback failed'))
        ..debugSink = ((message, cause) {
          if (cause != null) {
            debugCauses.add(cause);
            if (!debugReceived.isCompleted) debugReceived.complete();
          }
        });
      final startFuture = api.start();
      await debugReceived.future.timeout(const Duration(seconds: 3));
      expect(debugCauses.whereType<StateError>().map((e) => e.message), contains('state callback failed'));
      await _waitFor(() => api.state == NeoLinkState.running);
      var startCompleted = false;
      unawaited(startFuture.then((_) => startCompleted = true));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(startCompleted, isFalse, reason: 'start() must block even when callbacks throw.');

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
    });
  });

  group('NeoLinkAPI forwarding', () {
    test('TCP server command creates a transfer connection and forwards bidirectionally', () async {
      final connectEvents = <List<Object>>[];
      final disconnectEvents = <List<Object>>[];
      final trafficEvents = <List<Object>>[];
      final transferHandshake = Completer<String?>();
      final transferSocket = Completer<SecureSocket>();
      final connectSeen = Completer<void>();
      final disconnectSeen = Completer<void>();
      final trafficDone = Completer<void>();

      final local = await _LocalTcpEchoServer.start();
      addTearDown(local.close);

      final nps = await _MockNps.start(
        onHook: (socket) async {
          await socket.receiveStr(3000);
          await socket.sendStr('Connection build up successfully');
          await socket.sendStr(':>sendSocketTCP;socket-tcp;203.0.113.9:4567');
          await _hold(socket);
        },
        onTransfer: (socket) async {
          final handshake = await socket.receiveStr(3000);
          transferHandshake.complete(handshake);
          transferSocket.complete(socket);
        },
      );
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(localPort: local.port, tcp: true))
        ..onConnect = ((protocol, source, target) {
          connectEvents.add([protocol, source, target]);
          if (!connectSeen.isCompleted) connectSeen.complete();
        })
        ..onDisconnect = ((protocol, source, target) {
          disconnectEvents.add([protocol, source, target]);
          if (!disconnectSeen.isCompleted) disconnectSeen.complete();
        })
        ..onTraffic = ((protocol, direction, bytes) {
          trafficEvents.add([protocol, direction, bytes]);
          if (trafficEvents.length >= 2 && !trafficDone.isCompleted) trafficDone.complete();
        });

      final startFuture = api.start();
      expect(await transferHandshake.future.timeout(const Duration(seconds: 5)), 'TCP;socket-tcp');
      final transfer = await transferSocket.future.timeout(const Duration(seconds: 3));
      await connectSeen.future.timeout(const Duration(seconds: 3));
      await _waitFor(() => local.accepted == 1);

      expect(connectEvents.single[0], TransportProtocol.tcp);
      expect(connectEvents.single[1], const NeoLinkAddress('203.0.113.9', 4567));
      expect(connectEvents.single[2], NeoLinkAddress('localhost', local.port));

      final payload = List<int>.generate(24, (i) => (i * 7 + 3) & 0xFF);
      await transfer.sendBytes(payload);
      await _waitFor(() => local.received.length >= payload.length);
      final echoed = await transfer.receiveBytes(3000);
      expect(echoed, payload);
      await trafficDone.future.timeout(const Duration(seconds: 3));
      expect(
        trafficEvents.any((e) =>
            e[0] == TransportProtocol.tcp && e[1] == TrafficDirection.neoToLocal && e[2] == payload.length),
        isTrue,
      );
      expect(
        trafficEvents.any((e) =>
            e[0] == TransportProtocol.tcp && e[1] == TrafficDirection.localToNeo && e[2] == payload.length),
        isTrue,
      );

      await transfer.close();
      await disconnectSeen.future.timeout(const Duration(seconds: 5));
      expect(disconnectEvents.single[0], TransportProtocol.tcp);
      expect(disconnectEvents.single[1], const NeoLinkAddress('203.0.113.9', 4567));
      expect(disconnectEvents.single[2], NeoLinkAddress('localhost', local.port));

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
      expect(nps.errors, isEmpty);
    });

    test('UDP server command creates a transfer connection and forwards datagrams', () async {
      final connectEvents = <List<Object>>[];
      final disconnectEvents = <List<Object>>[];
      final trafficEvents = <List<Object>>[];
      final transferHandshake = Completer<String?>();
      final transferSocket = Completer<SecureSocket>();
      final connectSeen = Completer<void>();
      final disconnectSeen = Completer<void>();

      final local = await _LocalUdpEchoServer.start();
      addTearDown(local.close);

      final nps = await _MockNps.start(
        onHook: (socket) async {
          await socket.receiveStr(3000);
          await socket.sendStr('Connection build up successfully');
          await socket.sendStr(':>sendSocketUDP;socket-udp;203.0.113.10:4568');
          await _hold(socket);
        },
        onTransfer: (socket) async {
          final handshake = await socket.receiveStr(3000);
          transferHandshake.complete(handshake);
          transferSocket.complete(socket);
        },
      );
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(localPort: local.port, udp: true))
        ..onConnect = ((protocol, source, target) {
          connectEvents.add([protocol, source, target]);
          if (!connectSeen.isCompleted) connectSeen.complete();
        })
        ..onDisconnect = ((protocol, source, target) {
          disconnectEvents.add([protocol, source, target]);
          if (!disconnectSeen.isCompleted) disconnectSeen.complete();
        })
        ..onTraffic = ((protocol, direction, bytes) {
          trafficEvents.add([protocol, direction, bytes]);
        });

      final startFuture = api.start();
      expect(await transferHandshake.future.timeout(const Duration(seconds: 5)), 'UDP;socket-udp');
      final transfer = await transferSocket.future.timeout(const Duration(seconds: 3));
      await connectSeen.future.timeout(const Duration(seconds: 3));
      expect(connectEvents.single[0], TransportProtocol.udp);
      expect(connectEvents.single[1], const NeoLinkAddress('203.0.113.10', 4568));
      expect(connectEvents.single[2], NeoLinkAddress('localhost', local.port));

      final payload = [1, 2, 3, 4, 5, 6, 7];
      final outgoing = UDPTransformer.localToNeo(
        await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0),
        SecureSocket(),
        'localhost',
        1,
      ).serializeDatagramPacket(
        DatagramPacket(Uint8List.fromList(payload), InternetAddress.loopbackIPv4, local.port),
      );
      await transfer.sendBytes(outgoing);
      await _waitFor(() => local.received.length >= payload.length);
      expect(local.received, payload);

      final incoming = await transfer.receiveBytes(3000);
      expect(incoming, isNotNull);
      final decoded = UDPTransformer.deserializeToDatagramPacket(incoming);
      expect(decoded, isNotNull);
      expect(decoded!.data, payload);
      expect(decoded.address.address, '127.0.0.1');
      expect(decoded.port, local.port);
      await _waitFor(() => trafficEvents.length >= 2);
      expect(
        trafficEvents.any((e) =>
            e[0] == TransportProtocol.udp && e[1] == TrafficDirection.neoToLocal && e[2] == payload.length),
        isTrue,
      );
      expect(
        trafficEvents.any((e) =>
            e[0] == TransportProtocol.udp && e[1] == TrafficDirection.localToNeo && e[2] == payload.length),
        isTrue,
      );

      await transfer.close();
      await disconnectSeen.future.timeout(const Duration(seconds: 5));
      expect(disconnectEvents.single[0], TransportProtocol.udp);
      expect(disconnectEvents.single[1], const NeoLinkAddress('203.0.113.10', 4568));
      expect(disconnectEvents.single[2], NeoLinkAddress('localhost', local.port));

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
      expect(nps.errors, isEmpty);
    });

    test('local connection failure invokes onConnectLocalFailure and reports the error', () async {
      final unused = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final unusedPort = unused.port;
      await unused.close();
      final localFailure = Completer<void>();
      final errors = <String>[];
      final errorSeen = Completer<void>();

      final nps = await _MockNps.start(
        onHook: (socket) async {
          await socket.receiveStr(3000);
          await socket.sendStr('Connection build up successfully');
          await socket.sendStr(':>sendSocketTCP;missing;203.0.113.11:4569');
          await _hold(socket);
        },
        onTransfer: (socket) async {
          await _hold(socket);
        },
      );
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(localPort: unusedPort, tcp: true))
        ..onConnectLocalFailure = (() {
          if (!localFailure.isCompleted) localFailure.complete();
        })
        ..onError = ((message, cause) {
          errors.add(message);
          if (!errorSeen.isCompleted) errorSeen.complete();
        });

      final startFuture = api.start();
      await localFailure.future.timeout(const Duration(seconds: 5));
      await errorSeen.future.timeout(const Duration(seconds: 3));
      expect(localFailure.isCompleted, isTrue);
      expect(errors.single, isNotEmpty);

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
    });
  });

  group('NeoLinkAPI runtime protocol switch', () {
    test('sends native control flags and ignores identical requests', () async {
      final commands = <String?>[];
      final firstCommand = Completer<void>();
      final secondCommand = Completer<void>();
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        final first = await socket.receiveStr(3000);
        commands.add(first);
        if (!firstCommand.isCompleted) firstCommand.complete();
        final second = await socket.receiveStr(3000);
        commands.add(second);
        if (!secondCommand.isCompleted) secondCommand.complete();
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(tcp: true, udp: false));
      final startFuture = api.start();
      await _waitFor(() => api.state == NeoLinkState.running);
      await api.updateRuntimeProtocolFlags(false, true);
      await firstCommand.future.timeout(const Duration(seconds: 3));
      expect(commands.single, 'U');

      // Same flags again must be ignored (no wire message).
      await api.updateRuntimeProtocolFlags(false, true);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(commands, ['U']);

      // Switching back sends the new flags.
      await api.updateRuntimeProtocolFlags(true, false);
      await secondCommand.future.timeout(const Duration(seconds: 3));
      expect(commands, ['U', 'T']);

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
      expect(nps.errors, isEmpty);
    });

    test('grace window keeps old TCP dispatch alive right after switching', () async {
      final local = await _LocalTcpEchoServer.start();
      addTearDown(local.close);
      final transferHandshake = Completer<String?>();
      final connectSeen = Completer<void>();
      final nps = await _MockNps.start(
        onHook: (socket) async {
          await socket.receiveStr(3000);
          await socket.sendStr('Connection build up successfully');
          final command = await socket.receiveStr(3000);
          expect(command, 'U');
          await socket.sendStr(':>sendSocketTCP;socket-after-switch;203.0.113.20:4567');
          await _hold(socket);
        },
        onTransfer: (socket) async {
          transferHandshake.complete(await socket.receiveStr(3000));
        },
      );
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(localPort: local.port, tcp: true, udp: false))
        ..onConnect = ((_, __, ___) {
          if (!connectSeen.isCompleted) connectSeen.complete();
        });
      final startFuture = api.start();
      await _waitFor(() => api.state == NeoLinkState.running);
      await api.updateRuntimeProtocolFlags(false, true);
      expect(await transferHandshake.future.timeout(const Duration(seconds: 3)), 'TCP;socket-after-switch');
      await connectSeen.future.timeout(const Duration(seconds: 3));
      expect(local.accepted, 1);

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
    });

    test('port-in-use rejection rolls local flags back to the previous state', () async {
      final rejectionReceived = Completer<void>();
      final commands = <String?>[];
      final nps = await _MockNps.start(onHook: (socket) async {
        await socket.receiveStr(3000);
        await socket.sendStr('Connection build up successfully');
        final first = await socket.receiveStr(3000);
        commands.add(first);
        await socket.sendStr('This port is already in use. Please try with a different node.');
        final second = await socket.receiveStr(3000);
        commands.add(second);
        await _hold(socket);
      });
      addTearDown(nps.close);

      final api = NeoLinkAPI(nps.cfg(tcp: true, udp: false))
        ..onServerMessage = ((_) {
          if (!rejectionReceived.isCompleted) rejectionReceived.complete();
        });
      final startFuture = api.start();
      await _waitFor(() => api.state == NeoLinkState.running);
      await api.updateRuntimeProtocolFlags(false, true);
      await rejectionReceived.future.timeout(const Duration(seconds: 3));
      expect(commands, ['U']);

      // After rollback the local flags are (tcp=true, udp=false), so requesting
      // (false, true) again must produce another wire message.
      await api.updateRuntimeProtocolFlags(false, true);
      await _waitFor(() => commands.length >= 2);
      expect(commands, ['U', 'U']);

      await api.close();
      await startFuture.timeout(const Duration(seconds: 3));
    });
  });
}
