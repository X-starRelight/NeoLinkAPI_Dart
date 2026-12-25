/// Mutable configuration object exposed by NeoLinkAPI.
///
/// The five constructor parameters have no safe API defaults and are therefore
/// mandatory: remote domain, hook port, connect port, access key and local
/// service port.
class NeoLinkCfg {
  /// English protocol language identifier.
  static const String EN_US = 'en';

  /// Chinese protocol language identifier.
  static const String ZH_CH = 'zh';

  static const String DEFAULT_PROXY_IP = '';
  static const String DEFAULT_LOCAL_DOMAIN_NAME = 'localhost';
  static const int DEFAULT_HEARTBEAT_PACKET_DELAY = 1000;

  String _remoteDomainName;
  int _hookPort;
  int _hostConnectPort;
  String _localDomainName = DEFAULT_LOCAL_DOMAIN_NAME;
  int _localPort;
  String _key;
  String _proxyIPToLocalServer = DEFAULT_PROXY_IP;
  String _proxyIPToNeoServer = DEFAULT_PROXY_IP;
  int _heartBeatPacketDelay = DEFAULT_HEARTBEAT_PACKET_DELAY;
  bool _tcpEnabled = true;
  bool _udpEnabled = true;
  bool _ppv2Enabled = false;
  bool _debugMsg = false;
  String _language = ZH_CH;
  String _clientVersion = apiVersion;

  NeoLinkCfg(
    String remoteDomainName,
    int hookPort,
    int hostConnectPort,
    String key,
    int localPort,
  )   : _remoteDomainName = _requireText(remoteDomainName, 'remoteDomainName'),
        _hookPort = _requirePort(hookPort, 'hookPort'),
        _hostConnectPort = _requirePort(hostConnectPort, 'hostConnectPort'),
        _key = _requireText(key, 'key'),
        _localPort = _requirePort(localPort, 'localPort');

  NeoLinkCfg._copy(NeoLinkCfg source)
      : _remoteDomainName = source._remoteDomainName,
        _hookPort = source._hookPort,
        _hostConnectPort = source._hostConnectPort,
        _localDomainName = source._localDomainName,
        _localPort = source._localPort,
        _key = source._key,
        _proxyIPToLocalServer = source._proxyIPToLocalServer,
        _proxyIPToNeoServer = source._proxyIPToNeoServer,
        _heartBeatPacketDelay = source._heartBeatPacketDelay,
        _tcpEnabled = source._tcpEnabled,
        _udpEnabled = source._udpEnabled,
        _ppv2Enabled = source._ppv2Enabled,
        _debugMsg = source._debugMsg,
        _language = source._language,
        _clientVersion = source._clientVersion;

  static String _requireText(String? value, String fieldName) {
    if (value == null || value.trim().isEmpty) {
      throw ArgumentError('$fieldName must not be blank.');
    }
    return value.trim();
  }

  static String _nullToEmpty(String? value) => value == null ? '' : value.trim();

  static int _requirePort(int value, String fieldName) {
    if (value < 1 || value > 65535) {
      throw ArgumentError('$fieldName must be between 1 and 65535.');
    }
    return value;
  }

  static int _requirePositive(int value, String fieldName) {
    if (value < 1) {
      throw ArgumentError('$fieldName must be greater than 0.');
    }
    return value;
  }

  static String _normalizeLanguage(String? value) {
    final normalized = _requireText(value, 'language').toLowerCase().replaceAll('-', '_');
    switch (normalized) {
      case EN_US:
      case 'en_us':
      case 'english':
        return EN_US;
      case ZH_CH:
      case 'zh_ch':
      case 'zh_cn':
      case 'chinese':
        return ZH_CH;
      default:
        throw ArgumentError('language must be either NeoLinkCfg.EN_US or NeoLinkCfg.ZH_CH.');
    }
  }

  /// Returns an independent copy of this configuration.
  NeoLinkCfg copy() => NeoLinkCfg._copy(this);

  /// Validates that fields required for [NeoLinkAPI.start] are present.
  void requireStartReady() {
    if (_key.trim().isEmpty) {
      throw StateError('key must be configured before starting a NeoLinkCfg fetched from NKM.');
    }
    if (_localPort < 1 || _localPort > 65535) {
      throw StateError('localPort must be configured before starting a NeoLinkCfg fetched from NKM.');
    }
  }

  String get remoteDomainName => _remoteDomainName;
  set remoteDomainName(String value) => _remoteDomainName = _requireText(value, 'remoteDomainName');

  int get hookPort => _hookPort;
  set hookPort(int value) => _hookPort = _requirePort(value, 'hookPort');

  int get hostConnectPort => _hostConnectPort;
  set hostConnectPort(int value) => _hostConnectPort = _requirePort(value, 'hostConnectPort');

  String get localDomainName => _localDomainName;
  set localDomainName(String value) => _localDomainName = _requireText(value, 'localDomainName');

  int get localPort => _localPort;
  set localPort(int value) => _localPort = _requirePort(value, 'localPort');

  String get key => _key;
  set key(String value) => _key = _requireText(value, 'key');

  String get proxyIPToLocalServer => _proxyIPToLocalServer;
  set proxyIPToLocalServer(String? value) => _proxyIPToLocalServer = _nullToEmpty(value);

  String get proxyIPToNeoServer => _proxyIPToNeoServer;
  set proxyIPToNeoServer(String? value) => _proxyIPToNeoServer = _nullToEmpty(value);

  int get heartBeatPacketDelay => _heartBeatPacketDelay;
  set heartBeatPacketDelay(int value) => _heartBeatPacketDelay = _requirePositive(value, 'heartBeatPacketDelay');

  bool get tcpEnabled => _tcpEnabled;
  set tcpEnabled(bool value) => _tcpEnabled = value;

  bool get udpEnabled => _udpEnabled;
  set udpEnabled(bool value) => _udpEnabled = value;

  bool get ppv2Enabled => _ppv2Enabled;
  set ppv2Enabled(bool value) => _ppv2Enabled = value;

  String get language => _language;
  set language(String value) => _language = _normalizeLanguage(value);

  String get clientVersion => _clientVersion;
  set clientVersion(String value) => _clientVersion = _requireText(value, 'clientVersion');

  bool get debugMsg => _debugMsg;
  set debugMsg(bool value) => _debugMsg = value;

  /// Returns the protocol flag suffix (`""`, `"T"`, `"U"` or `"TU"`).
  String get protocolFlags => '${_tcpEnabled ? 'T' : ''}${_udpEnabled ? 'U' : ''}';

  /// The API package version, kept here to avoid a circular import.
  static const String apiVersion = '7.2.4';
}

/// Immutable NKM public node metadata.
class NeoNode {
  final String name;
  final String? realId;
  final String address;
  final String? iconSvg;
  final int hookPort;
  final int connectPort;

  NeoNode(
    String name,
    String? realId,
    String address,
    String? iconSvg,
    int hookPort,
    int connectPort,
  )   : name = _requireText(name, 'name'),
        realId = _normalizeOptionalText(realId),
        address = _requireText(address, 'address'),
        iconSvg = _normalizeOptionalText(iconSvg),
        hookPort = _requirePort(hookPort, 'hookPort'),
        connectPort = _requirePort(connectPort, 'connectPort');

  static String _requireText(String? value, String fieldName) {
    if (value == null || value.trim().isEmpty) {
      throw ArgumentError('$fieldName must not be blank.');
    }
    return value.trim();
  }

  static String? _normalizeOptionalText(String? value) {
    if (value == null || value.trim().isEmpty) return null;
    return value.trim();
  }

  static int _requirePort(int value, String fieldName) {
    if (value < 1 || value > 65535) {
      throw ArgumentError('$fieldName must be between 1 and 65535.');
    }
    return value;
  }

  /// Builds a tunnel configuration from this node and caller-owned credentials.
  NeoLinkCfg toCfg(String key, int localPort) => NeoLinkCfg(address, hookPort, connectPort, key, localPort);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is NeoNode &&
          hookPort == other.hookPort &&
          connectPort == other.connectPort &&
          name == other.name &&
          realId == other.realId &&
          address == other.address &&
          iconSvg == other.iconSvg);

  @override
  int get hashCode => Object.hash(name, realId, address, iconSvg, hookPort, connectPort);

  @override
  String toString() => 'NeoNode{'
      "name='$name'"
      ", realId='$realId'"
      ", address='$address'"
      ', iconSvg=${iconSvg == null ? 'null' : '<svg>'}'
      ', hookPort=$hookPort'
      ', connectPort=$connectPort'
      '}';
}
