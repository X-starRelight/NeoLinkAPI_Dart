import 'dart:io';

import 'exceptions.dart';
import 'neolink_state.dart';

class _LanguageData {
  final String connectionBuildUpSuccessfully;
  final String remotePortOccupied;
  final String portAlreadyInUse;
  final String accessDeniedForceExiting;
  final String noNetworkFlowLeft;
  final String unsupportedVersionPrefix;
  final String keyPrefix;
  final String keyAltPrefix;
  final String keyOutdatedSuffix;

  const _LanguageData(
    this.connectionBuildUpSuccessfully,
    this.remotePortOccupied,
    this.portAlreadyInUse,
    this.accessDeniedForceExiting,
    this.noNetworkFlowLeft,
    this.unsupportedVersionPrefix,
    this.keyPrefix,
    this.keyAltPrefix,
    this.keyOutdatedSuffix,
  );
}

const _LanguageData _english = _LanguageData(
  'Connection build up successfully',
  'Connection rejected: Port occupied by another node or limit reached.',
  'This port is already in use. Please try with a different node.',
  'Access denied , force exiting...',
  'This key have no network flow left ! Force exiting...',
  'Unsupported version ! It should be :',
  'Key ',
  'The key ',
  ' are out of date.',
);

const _LanguageData _chinese = _LanguageData(
  '服务器连接成功',
  '连接被拒绝：该端口已被其他节点占用，或已达到最大允许连接数。',
  '这个端口已经被占用了，请你更换节点重试。',
  '密钥错误，强制退出。。。',
  '这个密钥已经没有流量了，强制退出。。。',
  '不受支持的版本，应该为',
  '密钥 ',
  '这个密钥 ',
  ' 已经过期了。',
);

const List<_LanguageData> _allLanguages = [_english, _chinese];

/// Protocol text classification and parsing helpers (Java package-private
/// `NeoLinkProtocolSupport` mirror).
class NeoLinkProtocolSupport {
  static const String _noUpdateUrlResponse = 'false';
  static const String _enTunAddrPrefix = 'Use the address: ';
  static const String _enTunAddrSuffix = ' to start up connections.';
  static const String _zhTunAddrPrefix = '使用链接地址： ';
  static const String _zhTunAddrSuffix = ' 来从公网连接。';

  NeoLinkProtocolSupport._();

  static Exception? classifyRuntimeTerminalFailure(String? response) {
    final startupFailure = classifyStartupHandshakeFailure(response);
    if (startupFailure != null) return startupFailure;
    if (_equalsProtocolText(response, 'exitNoFlow')) {
      return NoMoreNetworkFlowException(response);
    }
    return null;
  }

  static String? normalizeUpdateURL(String? response) {
    if (response == null) return null;
    final normalized = response.trim();
    if (normalized.isEmpty || normalized.toLowerCase() == _noUpdateUrlResponse) {
      return null;
    }
    return normalized;
  }

  static Exception? classifyStartupHandshakeFailure(String? response) {
    if (response == null || response.trim().isEmpty) {
      return NeoLinkIOException('NeoProxyServer returned an empty startup response.');
    }
    if (_isUnsupportedVersionResponse(response)) {
      return UnSupportHostVersionException(response);
    }
    if (_isNoMoreNetworkFlowResponse(response)) {
      return NoMoreNetworkFlowException(response);
    }
    if (_isOutdatedKeyResponse(response)) {
      return OutDatedKeyException(response);
    }
    if (_isUnrecognizedKeyResponse(response)) {
      return UnRecognizedKeyException(response);
    }
    if (_isRemotePortOccupiedResponse(response)) {
      return PortOccupiedException(response);
    }
    if (isNoMorePortResponse(response)) {
      return NoMorePortException(response);
    }
    return null;
  }

  static bool isSuccessfulHandshakeResponse(String? response) {
    for (final languageData in _allLanguages) {
      if (_equalsProtocolText(response, languageData.connectionBuildUpSuccessfully)) {
        return true;
      }
    }
    return false;
  }

  static bool isNoMorePortResponse(String? response) {
    for (final languageData in _allLanguages) {
      if (_equalsProtocolText(response, languageData.portAlreadyInUse)) {
        return true;
      }
    }
    return false;
  }

  static String? parseTunAddrMessage(String? message) {
    if (message == null || message.trim().isEmpty) return null;
    final fromEnglish = _extractBetween(message, _enTunAddrPrefix, _enTunAddrSuffix);
    if (fromEnglish != null) return fromEnglish;
    return _extractBetween(message, _zhTunAddrPrefix, _zhTunAddrSuffix);
  }

  static NeoLinkAddress parseRemoteAddress(String? remoteAddress, String unknownHost) {
    if (remoteAddress == null || remoteAddress.trim().isEmpty) {
      return NeoLinkAddress(unknownHost, 0);
    }
    var value = remoteAddress.trim();
    if (value.startsWith('/')) {
      value = value.substring(1);
    }
    if (value.startsWith('[')) {
      final closingBracket = value.indexOf(']');
      if (closingBracket > 1) {
        final host = value.substring(1, closingBracket);
        final port = _parsePortAfter(value, closingBracket + 1);
        return NeoLinkAddress(host, port);
      }
    }
    final lastColon = value.lastIndexOf(':');
    if (lastColon > 0 && lastColon + 1 < value.length) {
      final host = value.substring(0, lastColon);
      final port = _parsePort(value.substring(lastColon + 1));
      if (port >= 0) {
        return NeoLinkAddress(host, port);
      }
    }
    return NeoLinkAddress(value, 0);
  }

  static String maskClientInfo(String clientInfo) {
    final parts = clientInfo.split(';');
    if (parts.length < 4) return clientInfo;
    parts[2] = _maskSecret(parts[2]);
    return parts.join(';');
  }

  static bool _isUnsupportedVersionResponse(String response) {
    for (final languageData in _allLanguages) {
      if (_startsWithProtocolText(response, languageData.unsupportedVersionPrefix)) {
        return true;
      }
    }
    return false;
  }

  static bool _isNoMoreNetworkFlowResponse(String response) {
    if (_equalsProtocolText(response, 'exitNoFlow')) return true;
    for (final languageData in _allLanguages) {
      if (_equalsProtocolText(response, languageData.noNetworkFlowLeft)) {
        return true;
      }
    }
    return false;
  }

  static bool _isOutdatedKeyResponse(String response) {
    for (final languageData in _allLanguages) {
      if (_isWrappedProtocolText(response, languageData.keyPrefix, languageData.keyOutdatedSuffix) ||
          _isWrappedProtocolText(response, languageData.keyAltPrefix, languageData.keyOutdatedSuffix)) {
        return true;
      }
    }
    return false;
  }

  static bool _isUnrecognizedKeyResponse(String response) {
    for (final languageData in _allLanguages) {
      if (_equalsProtocolText(response, languageData.accessDeniedForceExiting)) {
        return true;
      }
    }
    return false;
  }

  static bool _isRemotePortOccupiedResponse(String response) {
    for (final languageData in _allLanguages) {
      if (_equalsProtocolText(response, languageData.remotePortOccupied)) {
        return true;
      }
    }
    return false;
  }

  static bool _equalsProtocolText(String? response, String expected) =>
      _normalizeProtocolText(response) == _normalizeProtocolText(expected);

  static bool _startsWithProtocolText(String response, String expectedPrefix) =>
      _normalizeProtocolText(response).startsWith(_normalizeProtocolText(expectedPrefix));

  static bool _isWrappedProtocolText(String response, String prefix, String suffix) {
    final normalizedResponse = _normalizeProtocolText(response);
    return normalizedResponse.startsWith(_normalizeProtocolText(prefix)) &&
        normalizedResponse.endsWith(_normalizeProtocolText(suffix));
  }

  static String _normalizeProtocolText(String? response) => response == null ? '' : response.trim();

  static String? _extractBetween(String value, String prefix, String suffix) {
    final start = value.indexOf(prefix);
    if (start < 0) return null;
    final addressStart = start + prefix.length;
    final end = value.indexOf(suffix, addressStart);
    if (end < 0) return null;
    final address = value.substring(addressStart, end).trim();
    return address.isEmpty ? null : address;
  }

  static int _parsePortAfter(String value, int index) {
    if (index >= value.length || value.codeUnitAt(index) != 0x3A || index + 1 >= value.length) {
      return 0;
    }
    final port = _parsePort(value.substring(index + 1));
    return port >= 0 ? port : 0;
  }

  static int _parsePort(String value) {
    final port = int.tryParse(value);
    if (port == null) return -1;
    return port >= 0 && port <= 65535 ? port : -1;
  }

  static String _maskSecret(String? secret) {
    if (secret == null || secret.trim().isEmpty) return '';
    if (secret.length <= 4) return '****';
    return '${secret.substring(0, 2)}****${secret.substring(secret.length - 2)}';
  }
}

/// Unused import guard: `dart:io` is referenced through exception types that
/// implement [IOException]; keep this file self-contained.
// ignore: unused_element
void _keepIoImport(IOException e) {}
