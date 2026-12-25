import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

void main() {
  group('handshake response classification', () {
    test('recognizes successful responses in both languages', () {
      expect(NeoLinkProtocolSupport.isSuccessfulHandshakeResponse('Connection build up successfully'), isTrue);
      expect(NeoLinkProtocolSupport.isSuccessfulHandshakeResponse(' 服务器连接成功 '), isTrue);
      expect(NeoLinkProtocolSupport.isSuccessfulHandshakeResponse('something else'), isFalse);
      expect(NeoLinkProtocolSupport.isSuccessfulHandshakeResponse(null), isFalse);
    });

    test('classifies unsupported version responses', () {
      for (final text in [
        'Unsupported version ! It should be :6.0.1|7.0.0',
        '不受支持的版本，应该为 6.0.1|7.0.0',
      ]) {
        final result = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(text);
        expect(result, isA<UnSupportHostVersionException>(), reason: text);
        expect((result! as UnsupportedVersionException).serverResponse, text);
      }
    });

    test('classifies no-flow responses', () {
      for (final text in [
        'exitNoFlow',
        'This key have no network flow left ! Force exiting...',
        '这个密钥已经没有流量了，强制退出。。。',
      ]) {
        final result = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(text);
        expect(result, isA<NoMoreNetworkFlowException>(), reason: text);
      }
    });

    test('classifies outdated keys', () {
      for (final text in [
        'Key abc are out of date.',
        'The key abc are out of date.',
        '密钥 abc 已经过期了。',
        '这个密钥 abc 已经过期了。',
      ]) {
        final result = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(text);
        expect(result, isA<OutDatedKeyException>(), reason: text);
      }
    });

    test('classifies unrecognized keys', () {
      for (final text in [
        'Access denied , force exiting...',
        '密钥错误，强制退出。。。',
      ]) {
        final result = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(text);
        expect(result, isA<UnRecognizedKeyException>(), reason: text);
      }
    });

    test('classifies port allocation failures', () {
      final occupied = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(
        'Connection rejected: Port occupied by another node or limit reached.',
      );
      expect(occupied, isA<PortOccupiedException>());
      final occupiedZh = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(
        '连接被拒绝：该端口已被其他节点占用，或已达到最大允许连接数。',
      );
      expect(occupiedZh, isA<PortOccupiedException>());

      final noPort = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(
        'This port is already in use. Please try with a different node.',
      );
      expect(noPort, isA<NoMorePortException>());
      final noPortZh = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(
        '这个端口已经被占用了，请你更换节点重试。',
      );
      expect(noPortZh, isA<NoMorePortException>());
      expect(NeoLinkProtocolSupport.isNoMorePortResponse(
        '这个端口已经被占用了，请你更换节点重试。',
      ), isTrue);
    });

    test('returns null for unrecognized responses', () {
      expect(NeoLinkProtocolSupport.classifyStartupHandshakeFailure('hello'), isNull);
      expect(NeoLinkProtocolSupport.classifyStartupHandshakeFailure('Connection build up successfully'), isNull);
    });

    test('empty response maps to IOException with stable message', () {
      for (final value in [null, '', '   ']) {
        final result = NeoLinkProtocolSupport.classifyStartupHandshakeFailure(value);
        expect(result, isA<NeoLinkIOException>());
        expect(
          (result! as NeoLinkIOException).message,
          'NeoProxyServer returned an empty startup response.',
        );
      }
    });

    test('classifyRuntimeTerminalFailure also recognizes exitNoFlow', () {
      expect(
        NeoLinkProtocolSupport.classifyRuntimeTerminalFailure('exitNoFlow'),
        isA<NoMoreNetworkFlowException>(),
      );
      expect(
        NeoLinkProtocolSupport.classifyRuntimeTerminalFailure('Key k are out of date.'),
        isA<OutDatedKeyException>(),
      );
      expect(NeoLinkProtocolSupport.classifyRuntimeTerminalFailure('plain'), isNull);
    });
  });

  group('protocol parsing helpers', () {
    test('normalizeUpdateURL', () {
      expect(NeoLinkProtocolSupport.normalizeUpdateURL(null), isNull);
      expect(NeoLinkProtocolSupport.normalizeUpdateURL(''), isNull);
      expect(NeoLinkProtocolSupport.normalizeUpdateURL('  false  '), isNull);
      expect(NeoLinkProtocolSupport.normalizeUpdateURL('FALSE'), isNull);
      expect(
        NeoLinkProtocolSupport.normalizeUpdateURL(' https://example.com/update.zip '),
        'https://example.com/update.zip',
      );
    });

    test('parseTunAddrMessage handles English and Chinese forms', () {
      expect(
        NeoLinkProtocolSupport.parseTunAddrMessage(
          'Use the address: 203.0.113.10:44803 to start up connections.',
        ),
        '203.0.113.10:44803',
      );
      expect(
        NeoLinkProtocolSupport.parseTunAddrMessage(
          '使用链接地址： 203.0.113.10:44803 来从公网连接。',
        ),
        '203.0.113.10:44803',
      );
      expect(
        NeoLinkProtocolSupport.parseTunAddrMessage(
          'prefix Use the address: [2001:db8::1]:44803 to start up connections. suffix',
        ),
        '[2001:db8::1]:44803',
      );
      expect(NeoLinkProtocolSupport.parseTunAddrMessage('no address'), isNull);
      expect(NeoLinkProtocolSupport.parseTunAddrMessage('Use the address:   to start up connections.'), isNull);
      expect(NeoLinkProtocolSupport.parseTunAddrMessage(null), isNull);
      expect(NeoLinkProtocolSupport.parseTunAddrMessage('   '), isNull);
    });

    test('parseRemoteAddress', () {
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('/203.0.113.5:12345', 'unknown'),
        const NeoLinkAddress('203.0.113.5', 12345),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('203.0.113.5:12345', 'unknown'),
        const NeoLinkAddress('203.0.113.5', 12345),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('/[2001:db8::1]:443', 'unknown'),
        const NeoLinkAddress('2001:db8::1', 443),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('[2001:db8::1]', 'unknown'),
        const NeoLinkAddress('2001:db8::1', 0),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('example.com', 'unknown'),
        const NeoLinkAddress('example.com', 0),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('example.com:99999', 'unknown'),
        const NeoLinkAddress('example.com:99999', 0),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress(null, 'unknown'),
        const NeoLinkAddress('unknown', 0),
      );
      expect(
        NeoLinkProtocolSupport.parseRemoteAddress('  ', 'unknown'),
        const NeoLinkAddress('unknown', 0),
      );
    });

    test('maskClientInfo hides the access key', () {
      expect(
        NeoLinkProtocolSupport.maskClientInfo('zh;7.2.4;abcdef123456;TU'),
        'zh;7.2.4;ab****56;TU',
      );
      expect(NeoLinkProtocolSupport.maskClientInfo('zh;7.2.4;abc;TU'), 'zh;7.2.4;****;TU');
      expect(NeoLinkProtocolSupport.maskClientInfo('zh;7.2.4;;TU'), 'zh;7.2.4;;TU');
      expect(NeoLinkProtocolSupport.maskClientInfo('short'), 'short');
    });
  });

  group('typed exceptions', () {
    test('unsupported version preserves server response', () {
      final e = UnsupportedVersionException('unsupported:6.0.1|7.0.0');
      expect(e.serverResponse, 'unsupported:6.0.1|7.0.0');
      expect(e.message, contains('does not support'));
      expect(UnSupportHostVersionException('x').message, contains('x'));
    });

    test('NoSuchKeyException preserves server response', () {
      final e = NoSuchKeyException('access code denied');
      expect(e.serverResponse, 'access code denied');
      expect(e.message, 'NeoProxyServer rejected the access key: access code denied');
      expect(OutDatedKeyException('x'), isA<NoSuchKeyException>());
      expect(UnRecognizedKeyException('x'), isA<NoSuchKeyException>());
    });

    test('NoMoreNetworkFlowException default and custom messages', () {
      final defaulted = NoMoreNetworkFlowException();
      expect(defaulted.serverResponse, NoMoreNetworkFlowException.defaultServerResponse);
      expect(defaulted.message, contains('no network flow remains'));
      final custom = NoMoreNetworkFlowException('exitNoFlow');
      expect(custom.serverResponse, 'exitNoFlow');
      expect(custom.message, contains('exitNoFlow'));
    });

    test('port exceptions preserve server response', () {
      final noPort = NoMorePortException('full');
      expect(noPort.serverResponse, 'full');
      expect(noPort.message, 'NeoProxyServer cannot allocate the requested port: full');
      final occupied = PortOccupiedException('taken');
      expect(occupied.serverResponse, 'taken');
      expect(
        occupied.message,
        'NeoProxyServer rejected the requested node because the remote port quota is occupied: taken',
      );
    });

    test('timeout and EOF exceptions carry partial byte counts', () {
      final timeout = NeoLinkTimeoutException('timed out', 3, 'cause');
      expect(timeout, isA<NeoLinkIOException>());
      expect(timeout.partialBytes, 3);
      expect(timeout.cause, 'cause');
      final eof = NeoLinkEOFException('closed', 2);
      expect(eof, isA<NeoLinkIOException>());
      expect(eof.partialBytes, 2);
    });
  });
}
