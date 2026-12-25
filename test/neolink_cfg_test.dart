import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

void main() {
  group('NeoLinkCfg', () {
    test('validates constructor arguments', () {
      expect(
        () => NeoLinkCfg('', 44801, 44802, 'key', 25565),
        throwsArgumentError,
      );
      expect(
        () => NeoLinkCfg('nps.example', 0, 44802, 'key', 25565),
        throwsArgumentError,
      );
      expect(
        () => NeoLinkCfg('nps.example', 44801, 65536, 'key', 25565),
        throwsArgumentError,
      );
      expect(
        () => NeoLinkCfg('nps.example', 44801, 44802, '   ', 25565),
        throwsArgumentError,
      );
      expect(
        () => NeoLinkCfg('nps.example', 44801, 44802, 'key', -1),
        throwsArgumentError,
      );
    });

    test('applies documented defaults and trims text fields', () {
      final cfg = NeoLinkCfg(' nps.example ', 44801, 44802, ' key ', 25565);
      expect(cfg.remoteDomainName, 'nps.example');
      expect(cfg.hookPort, 44801);
      expect(cfg.hostConnectPort, 44802);
      expect(cfg.key, 'key');
      expect(cfg.localPort, 25565);
      expect(cfg.localDomainName, 'localhost');
      expect(cfg.proxyIPToLocalServer, '');
      expect(cfg.proxyIPToNeoServer, '');
      expect(cfg.heartBeatPacketDelay, 1000);
      expect(cfg.tcpEnabled, isTrue);
      expect(cfg.udpEnabled, isTrue);
      expect(cfg.ppv2Enabled, isFalse);
      expect(cfg.debugMsg, isFalse);
      expect(cfg.language, NeoLinkCfg.ZH_CH);
      expect(cfg.clientVersion, '7.2.4');
      expect(cfg.protocolFlags, 'TU');
    });

    test('setters validate values', () {
      final cfg = NeoLinkCfg('nps.example', 44801, 44802, 'key', 25565);
      expect(() => cfg.remoteDomainName = ' ', throwsArgumentError);
      expect(() => cfg.hookPort = 0, throwsArgumentError);
      expect(() => cfg.hostConnectPort = 70000, throwsArgumentError);
      expect(() => cfg.localDomainName = '', throwsArgumentError);
      expect(() => cfg.localPort = 0, throwsArgumentError);
      expect(() => cfg.key = ' ', throwsArgumentError);
      expect(() => cfg.heartBeatPacketDelay = 0, throwsArgumentError);
      expect(() => cfg.language = 'fr', throwsArgumentError);
      expect(() => cfg.clientVersion = ' ', throwsArgumentError);
    });

    test('normalizes language aliases', () {
      final cfg = NeoLinkCfg('nps.example', 44801, 44802, 'key', 25565);
      for (final alias in ['en', 'EN', 'en_us', 'en-US', 'english']) {
        cfg.language = alias;
        expect(cfg.language, NeoLinkCfg.EN_US, reason: alias);
      }
      for (final alias in ['zh', 'ZH', 'zh_ch', 'zh-cn', 'chinese']) {
        cfg.language = alias;
        expect(cfg.language, NeoLinkCfg.ZH_CH, reason: alias);
      }
    });

    test('protocolFlags reflects tcp/udp toggles', () {
      final cfg = NeoLinkCfg('nps.example', 44801, 44802, 'key', 25565);
      cfg.tcpEnabled = true;
      cfg.udpEnabled = true;
      expect(cfg.protocolFlags, 'TU');
      cfg.udpEnabled = false;
      expect(cfg.protocolFlags, 'T');
      cfg.tcpEnabled = false;
      cfg.udpEnabled = true;
      expect(cfg.protocolFlags, 'U');
      cfg.udpEnabled = false;
      expect(cfg.protocolFlags, '');
    });

    test('proxy setters accept null as empty and trim values', () {
      final cfg = NeoLinkCfg('nps.example', 44801, 44802, 'key', 25565);
      cfg.proxyIPToLocalServer = '  socks->127.0.0.1:1080  ';
      expect(cfg.proxyIPToLocalServer, 'socks->127.0.0.1:1080');
      cfg.proxyIPToNeoServer = null;
      expect(cfg.proxyIPToNeoServer, '');
      cfg.proxyIPToLocalServer = null;
      expect(cfg.proxyIPToLocalServer, '');
    });

    test('copy is independent and preserves all fields', () {
      final cfg = NeoLinkCfg('nps.example', 44801, 44802, 'key', 25565)
        ..localDomainName = '127.0.0.1'
        ..proxyIPToLocalServer = 'http->127.0.0.1:8080'
        ..proxyIPToNeoServer = 'socks->127.0.0.1:1080@u;p'
        ..heartBeatPacketDelay = 250
        ..tcpEnabled = false
        ..udpEnabled = true
        ..ppv2Enabled = true
        ..debugMsg = true
        ..language = 'en'
        ..clientVersion = '9.9.9';
      final copy = cfg.copy();
      expect(copy.remoteDomainName, cfg.remoteDomainName);
      expect(copy.hookPort, cfg.hookPort);
      expect(copy.hostConnectPort, cfg.hostConnectPort);
      expect(copy.key, cfg.key);
      expect(copy.localPort, cfg.localPort);
      expect(copy.localDomainName, cfg.localDomainName);
      expect(copy.proxyIPToLocalServer, cfg.proxyIPToLocalServer);
      expect(copy.proxyIPToNeoServer, cfg.proxyIPToNeoServer);
      expect(copy.heartBeatPacketDelay, cfg.heartBeatPacketDelay);
      expect(copy.tcpEnabled, cfg.tcpEnabled);
      expect(copy.udpEnabled, cfg.udpEnabled);
      expect(copy.ppv2Enabled, cfg.ppv2Enabled);
      expect(copy.debugMsg, cfg.debugMsg);
      expect(copy.language, cfg.language);
      expect(copy.clientVersion, cfg.clientVersion);

      copy.key = 'other';
      copy.tcpEnabled = true;
      copy.ppv2Enabled = false;
      expect(cfg.key, 'key');
      expect(cfg.tcpEnabled, isFalse);
      expect(cfg.ppv2Enabled, isTrue);
    });
  });

  group('NeoNode', () {
    test('validates and normalizes fields', () {
      final node = NeoNode(' 中国节点 ', ' id-1 ', ' nps.example ', ' <svg/> ', 44801, 44802);
      expect(node.name, '中国节点');
      expect(node.realId, 'id-1');
      expect(node.address, 'nps.example');
      expect(node.iconSvg, '<svg/>');
      expect(node.hookPort, 44801);
      expect(node.connectPort, 44802);
      expect(node.toString(), contains('<svg>'));
      expect(node.toString(), isNot(contains('<svg/>')));

      final blankOptional = NeoNode('n', '  ', 'a', '  ', 1, 65535);
      expect(blankOptional.realId, isNull);
      expect(blankOptional.iconSvg, isNull);

      expect(() => NeoNode('', 'id', 'a', null, 1, 2), throwsArgumentError);
      expect(() => NeoNode('n', 'id', '', null, 1, 2), throwsArgumentError);
      expect(() => NeoNode('n', 'id', 'a', null, 0, 2), throwsArgumentError);
      expect(() => NeoNode('n', 'id', 'a', null, 1, 65536), throwsArgumentError);
    });

    test('toCfg builds a tunnel configuration', () {
      final node = NeoNode('node', 'id', 'nps.example', null, 44801, 44802);
      final cfg = node.toCfg('secret', 25565);
      expect(cfg.remoteDomainName, 'nps.example');
      expect(cfg.hookPort, 44801);
      expect(cfg.hostConnectPort, 44802);
      expect(cfg.key, 'secret');
      expect(cfg.localPort, 25565);
    });

    test('implements value equality', () {
      final a = NeoNode('node', 'id', 'nps.example', '<svg/>', 44801, 44802);
      final b = NeoNode('node', 'id', 'nps.example', '<svg/>', 44801, 44802);
      final c = NeoNode('node', 'id2', 'nps.example', '<svg/>', 44801, 44802);
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(c));
    });
  });

  group('NeoLinkAPI facade', () {
    test('exposes version and parseTunAddrMessage', () {
      expect(NeoLinkAPI.version(), '7.2.4');
      expect(
        NeoLinkAPI.parseTunAddrMessage('Use the address: 1.2.3.4:1000 to start up connections.'),
        '1.2.3.4:1000',
      );
    });

    test('chaining setters return the same instance', () {
      final cfg = NeoLinkCfg('127.0.0.1', 44801, 44802, 'key', 25565);
      final api = NeoLinkAPI(cfg);
      expect(api.setOnStateChanged((_) {}), same(api));
      expect(api.setOnError((_, __) {}), same(api));
      expect(api.setOnServerMessage((_) {}), same(api));
      expect(api.setUnsupportedVersionDecision((_) => false), same(api));
      expect(api.setDebugSink((_, __) {}), same(api));
      expect(api.setOnConnect((_, __, ___) {}), same(api));
      expect(api.setOnDisconnect((_, __, ___) {}), same(api));
      expect(api.setOnTraffic((_, __, ___) {}), same(api));
      expect(api.setOnConnectNeoFailure(() {}), same(api));
      expect(api.setOnConnectLocalFailure(() {}), same(api));
    });

    test('PPv2 setter updates cfg and getter before start', () {
      final cfg = NeoLinkCfg('127.0.0.1', 44801, 44802, 'key', 25565);
      final api = NeoLinkAPI(cfg);
      expect(api.ppv2Enabled, isFalse);
      api.setPPV2Enabled(true);
      expect(api.ppv2Enabled, isTrue);
      expect(cfg.ppv2Enabled, isTrue);
      api.ppv2Enabled = false;
      expect(api.ppv2Enabled, isFalse);
      expect(cfg.ppv2Enabled, isFalse);
    });

    test('start rejects non-positive timeout without changing state', () async {
      final cfg = NeoLinkCfg('127.0.0.1', 44801, 44802, 'key', 25565);
      final api = NeoLinkAPI(cfg);
      await expectLater(api.start(0), throwsArgumentError);
      await expectLater(api.start(-5), throwsArgumentError);
      expect(api.state, NeoLinkState.stopped);
    });

    test('invalid proxy fails before entering STARTING', () async {
      final cfg = NeoLinkCfg('127.0.0.1', 44801, 44802, 'key', 25565)
        ..proxyIPToNeoServer = 'bogus';
      final api = NeoLinkAPI(cfg);
      final states = <NeoLinkState>[];
      api.onStateChanged = states.add;
      await expectLater(api.start(), throwsArgumentError);
      expect(api.state, NeoLinkState.stopped);
      expect(states, isEmpty);
    });

    test('getTunAddr waits until a tun address is announced', () async {
      final cfg = NeoLinkCfg('127.0.0.1', 44801, 44802, 'key', 25565);
      final api = NeoLinkAPI(cfg);
      var resolved = false;
      final future = api.getTunAddr().then((value) {
        resolved = true;
        return value;
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(resolved, isFalse);
      // A cancelled slot is replaced by start(); make sure the waiter stays
      // pending until close/start cleanup rather than completing with null.
      await api.close();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(resolved, isFalse);
      // Keep the pending future referenced so the analyzer does not flag it.
      expect(future.then((v) => v), isA<Future<String>>());
    });
  });
}
