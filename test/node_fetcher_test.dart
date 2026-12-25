import 'dart:convert';
import 'dart:io';

import 'package:neolink_api/neolink_api.dart';
import 'package:test/test.dart';

void main() {
  group('NodeFetcher.parseNodeMap', () {
    test('parses nodes keyed by realId with aliases and defaults', () {
      final payload = jsonEncode([
        {
          'realId': 'node-suqian',
          'name': '中国 - 宿迁官方',
          'address': 'p.ceroxe.top',
          'icon': "<svg viewBox='0 0 1 1'></svg>",
          'HOST_HOOK_PORT': 44801,
          'HOST_CONNECT_PORT': '44802',
        },
        {
          'realid': 'node-default',
          'name': ' Default ',
          'address': ' default.example ',
          'iconSvg': '',
          'hookPort': null,
        },
      ]);
      final nodes = NodeFetcher.parseNodeMap(payload);
      expect(nodes.keys, ['node-suqian', 'node-default']);
      final first = nodes['node-suqian']!;
      expect(first.name, '中国 - 宿迁官方');
      expect(first.realId, 'node-suqian');
      expect(first.address, 'p.ceroxe.top');
      expect(first.iconSvg, "<svg viewBox='0 0 1 1'></svg>");
      expect(first.hookPort, 44801);
      expect(first.connectPort, 44802);

      final second = nodes['node-default']!;
      expect(second.name, 'Default');
      expect(second.address, 'default.example');
      expect(second.iconSvg, isNull);
      expect(second.hookPort, NodeFetcher.DEFAULT_HOST_HOOK_PORT);
      expect(second.connectPort, NodeFetcher.DEFAULT_HOST_CONNECT_PORT);
    });

    test('rejects invalid JSON', () {
      expect(
        () => NodeFetcher.parseNodeMap('{not-json'),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'NKM node-list JSON is invalid.',
        )),
      );
    });

    test('rejects non-array root', () {
      expect(
        () => NodeFetcher.parseNodeMap('{}'),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'NKM node-list root must be a JSON array.',
        )),
      );
    });

    test('rejects non-object entry', () {
      expect(
        () => NodeFetcher.parseNodeMap('["x"]'),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'NKM node-list contains a non-object entry.',
        )),
      );
    });

    test('rejects missing required fields', () {
      for (final entry in [
        {'name': 'n', 'address': 'a'},
        {'realId': 'id', 'address': 'a'},
        {'realId': 'id', 'name': 'n'},
        {'realId': ' ', 'name': 'n', 'address': 'a'},
      ]) {
        expect(
          () => NodeFetcher.parseNodeMap(jsonEncode([entry])),
          throwsA(isA<NeoLinkIOException>().having(
            (e) => e.message,
            'message',
            'NKM node-list entry must contain non-blank realId, name and address.',
          )),
        );
      }
    });

    test('rejects duplicate realId', () {
      final payload = jsonEncode([
        {'realId': 'dup', 'name': 'a', 'address': 'h'},
        {'realId': 'dup', 'name': 'b', 'address': 'h'},
      ]);
      expect(
        () => NodeFetcher.parseNodeMap(payload),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'NKM node-list contains duplicate realId: dup',
        )),
      );
    });

    test('rejects invalid port values', () {
      Map<String, Object?> node(Object? port) => {
            'realId': 'id',
            'name': 'n',
            'address': 'a',
            'HOST_HOOK_PORT': port,
          };
      expect(
        () => NodeFetcher.parseNodeMap(jsonEncode([node(true)])),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Invalid port value type for HOST_HOOK_PORT.',
        )),
      );
      expect(
        () => NodeFetcher.parseNodeMap(jsonEncode([node('abc')])),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Invalid port value for HOST_HOOK_PORT: abc',
        )),
      );
      expect(
        () => NodeFetcher.parseNodeMap(jsonEncode([node(70000)])),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Port out of range for HOST_HOOK_PORT: 70000',
        )),
      );
      expect(
        () => NodeFetcher.parseNodeMap(jsonEncode([node(0)])),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'Port out of range for HOST_HOOK_PORT: 0',
        )),
      );
    });
  });

  group('NodeFetcher.getFromNKM', () {
    test('validates url and timeout before network access', () async {
      await expectLater(NodeFetcher.getFromNKM(''), throwsArgumentError);
      await expectLater(NodeFetcher.getFromNKM('ftp://example.com/nodes'), throwsArgumentError);
      await expectLater(NodeFetcher.getFromNKM('not a url'), throwsArgumentError);
      await expectLater(NodeFetcher.getFromNKM('http://127.0.0.1:1/nodes', 0), throwsArgumentError);
    });

    test('fetches and parses a 200 response', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      String? userAgent;
      String? path;
      server.listen((request) async {
        userAgent = request.headers.value(HttpHeaders.userAgentHeader);
        path = request.uri.path;
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode([
          {'realId': 'n1', 'name': 'Node 1', 'address': 'n1.example'},
        ]));
        await request.response.close();
      });

      final nodes = await NodeFetcher.getFromNKM('http://127.0.0.1:${server.port}/api/nodes', 3000);
      expect(path, '/api/nodes');
      expect(userAgent, 'NeoLinkAPI/7.2.4');
      expect(nodes, hasLength(1));
      expect(nodes['n1']!.address, 'n1.example');
    });

    test('maps non-200 status to NeoLinkIOException', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((request) async {
        request.response.statusCode = HttpStatus.serviceUnavailable;
        request.response.write('down');
        await request.response.close();
      });

      await expectLater(
        NodeFetcher.getFromNKM('http://127.0.0.1:${server.port}/nodes', 3000),
        throwsA(isA<NeoLinkIOException>().having(
          (e) => e.message,
          'message',
          'NKM node-list request failed with HTTP status 503.',
        )),
      );
    });
  });
}
