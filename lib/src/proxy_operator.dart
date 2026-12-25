import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'exceptions.dart';
import 'raw_connection.dart';
import 'secure_socket.dart';

enum _ProxyType { direct, socks, http }

class _ProxySettings {
  final _ProxyType type;
  final String proxyHost;
  final int proxyPort;
  final String targetHost;
  final String? username;
  final String? password;

  const _ProxySettings(this.type, this.proxyHost, this.proxyPort, this.targetHost, this.username, this.password);

  factory _ProxySettings.direct(String targetHost) =>
      _ProxySettings(_ProxyType.direct, '', 0, targetHost, null, null);

  bool get hasProxy => type != _ProxyType.direct;

  bool get hasCredentials => hasProxy && username != null && password != null;
}

class _HostPort {
  final String host;
  final int port;

  const _HostPort(this.host, this.port);
}

/// Per-instance proxy parser and SOCKS5 / HTTP CONNECT handshake driver.
class ProxyOperator {
  static const int TO_NEO = 0;
  static const int TO_LOCAL = 1;

  static const int _socksVersion = 0x05;
  static const int _socksAuthVersion = 0x01;
  static const int _socksNoAuth = 0x00;
  static const int _socksUserPass = 0x02;
  static const int _socksConnect = 0x01;
  static const int _socksAddressIpv4 = 0x01;
  static const int _socksAddressDomain = 0x03;
  static const int _socksAddressIpv6 = 0x04;
  static const int _maxSocksFieldLength = 255;

  final _ProxySettings _toNeo;
  final _ProxySettings _toLocal;

  ProxyOperator(String remoteHost, String localHost, String? proxyToNeoServer, String? proxyToLocalServer)
      : _toNeo = _parse(proxyToNeoServer, remoteHost),
        _toLocal = _parse(proxyToLocalServer, localHost);

  static _ProxySettings _parse(String? proxyConfig, String targetHost) {
    if (proxyConfig == null || proxyConfig.trim().isEmpty) {
      return _ProxySettings.direct(targetHost);
    }
    final trimmedConfig = proxyConfig.trim();
    final arrow = trimmedConfig.indexOf('->');
    if (arrow < 0) {
      throw ArgumentError('Invalid proxy format. Expected type->host:port[@user;password].');
    }
    final typePart = trimmedConfig.substring(0, arrow);
    final rest = trimmedConfig.substring(arrow + 2);
    if (rest.trim().isEmpty) {
      throw ArgumentError('Invalid proxy format. Expected type->host:port[@user;password].');
    }

    final _ProxyType proxyType;
    switch (typePart.trim().toLowerCase()) {
      case 'socks':
        proxyType = _ProxyType.socks;
        break;
      case 'http':
        proxyType = _ProxyType.http;
        break;
      case 'direct':
        proxyType = _ProxyType.direct;
        break;
      default:
        throw ArgumentError('Unsupported proxy type: $typePart');
    }

    final at = rest.indexOf('@');
    final hostPortPart = at < 0 ? rest : rest.substring(0, at);
    final hostPort = _parseHostPort(hostPortPart);

    String? username;
    String? password;
    if (at >= 0) {
      final authPart = rest.substring(at + 1);
      final semicolon = authPart.indexOf(';');
      if (semicolon < 0 || authPart.substring(0, semicolon).trim().isEmpty) {
        throw ArgumentError('Invalid proxy authentication format. Expected user;password.');
      }
      username = authPart.substring(0, semicolon);
      password = authPart.substring(semicolon + 1);
    }

    return _ProxySettings(proxyType, hostPort.host, hostPort.port, targetHost, username, password);
  }

  static _HostPort _parseHostPort(String value) {
    if (value.trim().isEmpty) {
      throw ArgumentError('Proxy address must not be blank.');
    }
    final trimmed = value.trim();
    if (trimmed.startsWith('[')) {
      final closingBracket = trimmed.indexOf(']');
      if (closingBracket <= 1 ||
          closingBracket + 2 > trimmed.length ||
          trimmed.codeUnitAt(closingBracket + 1) != 0x3A) {
        throw ArgumentError('Invalid IPv6 proxy address: $value');
      }
      return _HostPort(
        trimmed.substring(1, closingBracket),
        _parseProxyPort(trimmed.substring(closingBracket + 2)),
      );
    }
    final colon = trimmed.indexOf(':');
    if (colon < 0 || trimmed.substring(0, colon).trim().isEmpty) {
      throw ArgumentError('Invalid proxy address: $value');
    }
    return _HostPort(trimmed.substring(0, colon), _parseProxyPort(trimmed.substring(colon + 1)));
  }

  static int _parseProxyPort(String value) {
    final port = int.tryParse(value.trim());
    if (port == null) {
      throw ArgumentError('Proxy port must be an integer.');
    }
    if (port < 1 || port > 65535) {
      throw ArgumentError('Proxy port must be between 1 and 65535.');
    }
    return port;
  }

  bool hasProxy(int socketType) => _settingsFor(socketType).hasProxy;

  _ProxySettings _settingsFor(int socketType) => socketType == TO_NEO ? _toNeo : _toLocal;

  /// Opens a connection to the configured target, running the SOCKS5 or HTTP
  /// CONNECT handshake when a proxy is configured.
  Future<RawConnection> getHandledConnection(int socketType, int targetPort, int connectTimeoutMillis) async {
    final settings = _settingsFor(socketType);
    if (!settings.hasProxy) {
      return RawConnection.connect(settings.targetHost, targetPort, timeoutMillis: connectTimeoutMillis);
    }

    RawConnection? connection;
    try {
      connection = await RawConnection.connect(
        settings.proxyHost,
        settings.proxyPort,
        timeoutMillis: connectTimeoutMillis,
      );
      if (settings.type == _ProxyType.socks) {
        await _connectViaSocks5(connection, settings, targetPort, connectTimeoutMillis);
      } else if (settings.type == _ProxyType.http) {
        await _connectViaHttp(connection, settings, targetPort, connectTimeoutMillis);
      } else {
        throw NeoLinkIOException('Unsupported proxy type: ${settings.type}');
      }
      return connection;
    } catch (e) {
      if (connection != null) {
        try {
          await connection.close();
        } catch (_) {}
      }
      rethrow;
    }
  }

  /// Opens a connection through [getHandledConnection] and wraps it in a
  /// [SecureSocket] with deferred handshake.
  Future<SecureSocket> getHandledSecureSocket(int socketType, int targetPort, int connectTimeoutMillis) async {
    final connection = await getHandledConnection(socketType, targetPort, connectTimeoutMillis);
    return SecureSocket.fromConnection(connection);
  }

  static Future<Uint8List> _readExact(RawConnection connection, int length, int timeoutMillis) async {
    try {
      return await connection.readExact(
        length,
        timeoutMillis: timeoutMillis,
        eofMessage: 'Proxy closed the connection during handshake.',
        timeoutMessage: 'Proxy handshake timed out.',
      );
    } on NeoLinkEOFException {
      throw NeoLinkIOException('Proxy closed the connection during handshake.');
    }
  }

  static Future<int> _readByte(RawConnection connection, int timeoutMillis) async {
    final bytes = await _readExact(connection, 1, timeoutMillis);
    return bytes[0];
  }

  static Future<void> _connectViaSocks5(
    RawConnection connection,
    _ProxySettings settings,
    int targetPort,
    int timeoutMillis,
  ) async {
    if (settings.hasCredentials) {
      await connection.writeAll(<int>[_socksVersion, 0x02, _socksNoAuth, _socksUserPass]);
    } else {
      await connection.writeAll(<int>[_socksVersion, 0x01, _socksNoAuth]);
    }

    final negotiation = await _readExact(connection, 2, timeoutMillis);
    if (negotiation[0] != _socksVersion) {
      throw NeoLinkIOException('Invalid SOCKS5 negotiation response.');
    }
    final selectedMethod = negotiation[1];
    if (selectedMethod == 0xFF) {
      throw NeoLinkIOException('SOCKS5 proxy rejected all authentication methods.');
    }
    if (selectedMethod == _socksUserPass) {
      await _authenticateSocks5(connection, settings, timeoutMillis);
    } else if (selectedMethod != _socksNoAuth) {
      throw NeoLinkIOException('Unsupported SOCKS5 authentication method: $selectedMethod');
    }

    final request = BytesBuilder(copy: false);
    request.add(<int>[_socksVersion, _socksConnect, 0x00]);
    _writeSocksAddress(request, settings.targetHost);
    request.add(<int>[(targetPort >>> 8) & 0xFF, targetPort & 0xFF]);
    await connection.writeAll(request.toBytes());

    final response = await _readExact(connection, 4, timeoutMillis);
    if (response[0] != _socksVersion) {
      throw NeoLinkIOException('Invalid SOCKS5 connect response.');
    }
    final status = response[1];
    if (status != 0x00) {
      throw NeoLinkIOException('SOCKS5 connect failed with status: $status');
    }
    await _consumeSocksBoundAddress(connection, response[3], timeoutMillis);
  }

  static Future<void> _authenticateSocks5(
    RawConnection connection,
    _ProxySettings settings,
    int timeoutMillis,
  ) async {
    final username = utf8.encode(settings.username ?? '');
    final password = utf8.encode(settings.password ?? '');
    if (username.length > _maxSocksFieldLength || password.length > _maxSocksFieldLength) {
      throw NeoLinkIOException('SOCKS5 username and password must be at most 255 bytes.');
    }
    final request = BytesBuilder(copy: false)
      ..add(<int>[_socksAuthVersion, username.length])
      ..add(username)
      ..add(<int>[password.length])
      ..add(password);
    await connection.writeAll(request.toBytes());

    final response = await _readExact(connection, 2, timeoutMillis);
    if (response[0] != _socksAuthVersion || response[1] != 0x00) {
      throw NeoLinkIOException('SOCKS5 username/password authentication failed.');
    }
  }

  static void _writeSocksAddress(BytesBuilder out, String host) {
    final unbracketedHost = _unbracketIpv6(host);
    if (_isIpv4Literal(unbracketedHost)) {
      final address = InternetAddress.tryParse(unbracketedHost);
      if (address == null || address.rawAddress.length != 4) {
        throw NeoLinkIOException('Invalid IPv4 proxy target address: $unbracketedHost');
      }
      out.add(<int>[_socksAddressIpv4]);
      out.add(address.rawAddress);
      return;
    }
    if (_isIpv6Literal(unbracketedHost)) {
      final address = InternetAddress.tryParse(unbracketedHost);
      if (address == null || address.rawAddress.length != 16) {
        throw NeoLinkIOException('Invalid IPv6 proxy target address: $unbracketedHost');
      }
      out.add(<int>[_socksAddressIpv6]);
      out.add(address.rawAddress);
      return;
    }
    final hostBytes = utf8.encode(unbracketedHost);
    if (hostBytes.length > _maxSocksFieldLength) {
      throw NeoLinkIOException('SOCKS5 target host is too long: $unbracketedHost');
    }
    out.add(<int>[_socksAddressDomain, hostBytes.length]);
    out.add(hostBytes);
  }

  static Future<void> _consumeSocksBoundAddress(
    RawConnection connection,
    int addressType,
    int timeoutMillis,
  ) async {
    switch (addressType) {
      case _socksAddressIpv4:
        await _readExact(connection, 4, timeoutMillis);
        break;
      case _socksAddressIpv6:
        await _readExact(connection, 16, timeoutMillis);
        break;
      case _socksAddressDomain:
        final length = await _readByte(connection, timeoutMillis);
        await _readExact(connection, length, timeoutMillis);
        break;
      default:
        throw NeoLinkIOException('Unsupported SOCKS5 bound address type: $addressType');
    }
    await _readExact(connection, 2, timeoutMillis);
  }

  static Future<void> _connectViaHttp(
    RawConnection connection,
    _ProxySettings settings,
    int targetPort,
    int timeoutMillis,
  ) async {
    final authority = _formatAuthority(settings.targetHost, targetPort);
    final request = StringBuffer()
      ..write('CONNECT $authority HTTP/1.1\r\n')
      ..write('Host: $authority\r\n')
      ..write('Proxy-Connection: Keep-Alive\r\n');
    if (settings.hasCredentials) {
      final token = '${settings.username}:${settings.password}';
      final encoded = base64.encode(utf8.encode(token));
      request.write('Proxy-Authorization: Basic $encoded\r\n');
    }
    request.write('\r\n');
    await connection.writeAll(latin1.encode(request.toString()));

    final responseHeader = await _readHttpHeader(connection, timeoutMillis);
    final statusLine = _firstLine(responseHeader);
    if (!statusLine.startsWith('HTTP/')) {
      throw NeoLinkIOException('Invalid HTTP proxy response: $statusLine');
    }
    final parts = statusLine.split(' ');
    if (parts.length < 2 || parts[1] != '200') {
      throw NeoLinkIOException('HTTP proxy CONNECT failed: $statusLine');
    }
  }

  static String _firstLine(String header) {
    for (var i = 0; i < header.length; i++) {
      final unit = header.codeUnitAt(i);
      if (unit == 0x0A || unit == 0x0D) {
        return header.substring(0, i);
      }
    }
    return header;
  }

  static Future<String> _readHttpHeader(RawConnection connection, int timeoutMillis) async {
    final header = StringBuffer();
    var state = 0;
    while (true) {
      final next = await _readByte(connection, timeoutMillis);
      header.writeCharCode(next);
      switch (state) {
        case 0:
          state = next == 0x0D ? 1 : 0;
          break;
        case 1:
          state = next == 0x0A ? 2 : 0;
          break;
        case 2:
          state = next == 0x0D ? 3 : 0;
          break;
        case 3:
          state = next == 0x0A ? 4 : 0;
          break;
      }
      if (state == 4) {
        return header.toString();
      }
      if (header.length > 16 * 1024) {
        throw NeoLinkIOException('HTTP proxy response header is too large.');
      }
    }
  }

  static String _formatAuthority(String host, int port) {
    final unbracketedHost = _unbracketIpv6(host);
    if (_isIpv6Literal(unbracketedHost)) {
      return '[$unbracketedHost]:$port';
    }
    return '$unbracketedHost:$port';
  }

  static String _unbracketIpv6(String host) {
    final trimmed = host.trim();
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      return trimmed.substring(1, trimmed.length - 1);
    }
    return trimmed;
  }

  static bool _isIpv4Literal(String host) => RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);

  static bool _isIpv6Literal(String host) => host.contains(':');
}
