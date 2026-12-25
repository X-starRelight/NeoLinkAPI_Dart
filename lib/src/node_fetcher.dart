import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'exceptions.dart';
import 'neolink_cfg.dart';

/// Fetches public NeoLink node definitions from NKM.
class NodeFetcher {
  static const int DEFAULT_TIMEOUT_MILLIS = 1000;
  static const int DEFAULT_HOST_HOOK_PORT = 44801;
  static const int DEFAULT_HOST_CONNECT_PORT = 44802;

  NodeFetcher._();

  /// Fetches the NKM node list with the desktop default 1 second timeout.
  static Future<Map<String, NeoNode>> getFromNKM(String url,
      [int timeoutMillis = DEFAULT_TIMEOUT_MILLIS]) async {
    final endpoint = _parseEndpoint(url);
    if (timeoutMillis < 1) {
      throw ArgumentError('timeoutMillis must be greater than 0.');
    }

    final client = HttpClient()
      ..connectionTimeout = Duration(milliseconds: timeoutMillis)
      ..userAgent = 'NeoLinkAPI/${NeoLinkCfg.apiVersion}';
    try {
      final request = await client.getUrl(endpoint).timeout(Duration(milliseconds: timeoutMillis));
      request.followRedirects = true;
      final response = await request.close().timeout(Duration(milliseconds: timeoutMillis));
      final statusCode = response.statusCode;
      if (statusCode != HttpStatus.ok) {
        await response.drain<void>().catchError((_) {});
        throw NeoLinkIOException('NKM node-list request failed with HTTP status $statusCode.');
      }
      final body = await utf8.decodeStream(response).timeout(Duration(milliseconds: timeoutMillis));
      return parseNodeMap(body);
    } on TimeoutException catch (e) {
      throw NeoLinkIOException('NKM node-list request timed out.', e);
    } finally {
      client.close(force: true);
    }
  }

  /// Parses a NKM node-list JSON payload into an insertion-ordered map keyed
  /// by each node's `realId`.
  static Map<String, NeoNode> parseNodeMap(String json) {
    Object? root;
    try {
      root = jsonDecode(json);
    } on FormatException catch (e) {
      throw NeoLinkIOException('NKM node-list JSON is invalid.', e);
    }
    if (root is! List) {
      throw NeoLinkIOException('NKM node-list root must be a JSON array.');
    }

    final result = <String, NeoNode>{};
    for (final node in root) {
      if (node is! Map) {
        throw NeoLinkIOException('NKM node-list contains a non-object entry.');
      }
      final item = node;
      final realId = _readText(item, const ['realId', 'realid']);
      final name = _readText(item, const ['name']);
      final address = _readText(item, const ['address']);
      if (_isBlank(realId) || _isBlank(name) || _isBlank(address)) {
        throw NeoLinkIOException('NKM node-list entry must contain non-blank realId, name and address.');
      }
      final iconSvg = _readText(item, const ['icon', 'iconSvg']);
      final hookPort = _readPort(item, DEFAULT_HOST_HOOK_PORT, const ['HOST_HOOK_PORT', 'hookPort']);
      final connectPort = _readPort(item, DEFAULT_HOST_CONNECT_PORT, const ['HOST_CONNECT_PORT', 'connectPort']);
      final parsedNode = NeoNode(name!, realId!, address!, iconSvg, hookPort, connectPort);
      if (result.containsKey(realId)) {
        throw NeoLinkIOException('NKM node-list contains duplicate realId: $realId');
      }
      result[realId] = parsedNode;
    }
    return result;
  }

  static Uri _parseEndpoint(String? url) {
    if (url == null || url.trim().isEmpty) {
      throw ArgumentError('url must not be blank.');
    }
    final trimmed = url.trim();
    final endpoint = Uri.tryParse(trimmed);
    final scheme = endpoint?.scheme.toLowerCase();
    if (endpoint == null || (scheme != 'http' && scheme != 'https') || endpoint.host.isEmpty) {
      throw ArgumentError('url must use http or https.');
    }
    return endpoint;
  }

  static String? _readText(Map<dynamic, dynamic> item, List<String> aliases) {
    for (final alias in aliases) {
      final value = item[alias];
      if (value is String) return value.trim();
    }
    return null;
  }

  static int _readPort(Map<dynamic, dynamic> item, int defaultValue, List<String> aliases) {
    for (final alias in aliases) {
      final value = item[alias];
      if (value == null) continue;
      if (value is bool || value is! num && value is! String) {
        throw NeoLinkIOException('Invalid port value type for $alias.');
      }
      final rawValue = value is String ? value : value.toString();
      final port = _parseIntegralPort(rawValue, alias);
      if (port < 1 || port > 65535) {
        throw NeoLinkIOException('Port out of range for $alias: $port');
      }
      return port;
    }
    return defaultValue;
  }

  static int _parseIntegralPort(String rawValue, String fieldName) {
    final normalized = rawValue.trim();
    if (!RegExp(r'^[+-]?\d+$').hasMatch(normalized)) {
      throw NeoLinkIOException('Invalid port value for $fieldName: $rawValue');
    }
    final parsed = int.tryParse(normalized);
    if (parsed == null) {
      throw NeoLinkIOException('Invalid port value for $fieldName: $rawValue');
    }
    return parsed;
  }

  static bool _isBlank(String? value) => value == null || value.trim().isEmpty;
}
