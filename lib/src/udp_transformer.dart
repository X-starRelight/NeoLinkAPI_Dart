import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'debugger.dart';
import 'exceptions.dart';
import 'secure_socket.dart';
import 'transformer_types.dart';

const int _magic = 0xDEADBEEF;
const int _serializedHeaderFixedLength = 4 + 4 + 4 + 2;
const int _ipv4Length = 4;
const int _ipv6Length = 16;
const int _maxUdpPayloadLength = 65535;
const int _serializationCapacity = _serializedHeaderFixedLength + _ipv6Length + _maxUdpPayloadLength;

/// Replacement for Java's `java.net.DatagramPacket`.
class DatagramPacket {
  final Uint8List data;
  final InternetAddress address;
  final int port;

  DatagramPacket(this.data, this.address, this.port);

  int get length => data.length;

  int get offset => 0;
}

/// Bidirectional UDP forwarding worker using NeoLink's `0xDEADBEEF`
/// serialization format.
class UDPTransformer {
  static const int MODE_NEO_TO_LOCAL = 0;
  static const int MODE_LOCAL_TO_NEO = 1;

  final RawDatagramSocket _plainSocket;
  final SecureSocket _secureSocket;
  final int _mode;
  final String _localHost;
  final int _localPort;
  final bool _debugEnabled;
  final TransformerDebugSink _debugSink;
  final TrafficSink _trafficSink;

  /// Creates a NEO -> LOCAL transformer (frames from [secureSender] are sent as
  /// UDP datagrams to `localHost:localPort`).
  UDPTransformer.neoToLocal(
    SecureSocket secureSender,
    RawDatagramSocket localReceiver,
    String localHost,
    int localPort, {
    bool? debugEnabled,
    TransformerDebugSink? debugSink,
    TrafficSink? trafficSink,
  })  : _secureSocket = secureSender,
        _plainSocket = localReceiver,
        _mode = MODE_NEO_TO_LOCAL,
        _localHost = localHost,
        _localPort = localPort,
        _debugEnabled = debugEnabled ?? Debugger.enabled,
        _debugSink = debugSink ?? _defaultDebugSink,
        _trafficSink = trafficSink ?? _noopTrafficSink;

  /// Creates a LOCAL -> NEO transformer (datagrams received on [localSender]
  /// are serialized and sent through [secureReceiver]).
  UDPTransformer.localToNeo(
    RawDatagramSocket localSender,
    SecureSocket secureReceiver,
    String localHost,
    int localPort, {
    bool? debugEnabled,
    TransformerDebugSink? debugSink,
    TrafficSink? trafficSink,
  })  : _plainSocket = localSender,
        _secureSocket = secureReceiver,
        _mode = MODE_LOCAL_TO_NEO,
        _localHost = localHost,
        _localPort = localPort,
        _debugEnabled = debugEnabled ?? Debugger.enabled,
        _debugSink = debugSink ?? _defaultDebugSink,
        _trafficSink = trafficSink ?? _noopTrafficSink;

  static void _noopTrafficSink(int bytes) {}

  static void _defaultDebugSink(String? message, Object? cause) {
    if (message != null) {
      Debugger.emit(message, null);
    }
    if (cause is Exception) {
      Debugger.emit(null, cause);
    }
  }

  /// Deserializes a NeoLink UDP frame. Returns `null` for malformed packets.
  static DatagramPacket? deserializeToDatagramPacket(
    Uint8List? serializedData, {
    bool debugEnabled = false,
    TransformerDebugSink? debugSink,
  }) {
    final sink = debugSink ?? _defaultDebugSink;
    if (serializedData == null || serializedData.length < _serializedHeaderFixedLength + _ipv4Length) {
      _emitMalformed('Serialized UDP packet is too short', null, debugEnabled, sink);
      return null;
    }
    final buffer = ByteData.sublistView(serializedData);
    final magic = buffer.getUint32(0, Endian.big);
    if (magic != _magic) {
      _emitMalformed('Invalid magic number in serialized data', null, debugEnabled, sink);
      return null;
    }
    final dataLen = buffer.getInt32(4, Endian.big);
    final ipLen = buffer.getInt32(8, Endian.big);
    if (dataLen < 0 || dataLen > _maxUdpPayloadLength) {
      _emitMalformed('Invalid UDP data length: $dataLen', null, debugEnabled, sink);
      return null;
    }
    if (ipLen != _ipv4Length && ipLen != _ipv6Length) {
      _emitMalformed('Invalid IP address length: $ipLen', null, debugEnabled, sink);
      return null;
    }
    final expectedLength = _serializedHeaderFixedLength + ipLen + dataLen;
    if (serializedData.length != expectedLength) {
      _emitMalformed('Serialized UDP packet length mismatch', null, debugEnabled, sink);
      return null;
    }
    final ipBytes = Uint8List.sublistView(serializedData, 12, 12 + ipLen);
    final InternetAddress address;
    try {
      address = InternetAddress.fromRawAddress(ipBytes);
    } catch (e) {
      _emitMalformed(null, e, debugEnabled, sink);
      return null;
    }
    final port = buffer.getUint16(12 + ipLen, Endian.big);
    final dataStart = _serializedHeaderFixedLength + ipLen;
    final data = Uint8List.fromList(Uint8List.sublistView(serializedData, dataStart, dataStart + dataLen));
    return DatagramPacket(data, address, port);
  }

  static void _emitMalformed(String? message, Object? cause, bool debugEnabled, TransformerDebugSink sink) {
    if (!debugEnabled) return;
    try {
      sink(message, cause);
    } catch (_) {
      // Malformed packet diagnostics are observational only.
    }
  }

  /// Serializes [packet] into the NeoLink UDP wire format.
  Uint8List serializeDatagramPacket(DatagramPacket packet) {
    final ipBytes = packet.address.rawAddress;
    final ipLength = ipBytes.length;
    final length = packet.length;
    final totalLen = _serializedHeaderFixedLength + ipLength + length;
    if (totalLen > _serializationCapacity) {
      throw ArgumentError('UDP packet too large for serialization buffer: $totalLen');
    }
    final out = Uint8List(totalLen);
    final buffer = ByteData.sublistView(out);
    buffer.setUint32(0, _magic, Endian.big);
    buffer.setInt32(4, length, Endian.big);
    buffer.setInt32(8, ipLength, Endian.big);
    out.setRange(12, 12 + ipLength, ipBytes);
    buffer.setUint16(12 + ipLength, packet.port & 0xFFFF, Endian.big);
    out.setRange(_serializedHeaderFixedLength + ipLength, totalLen, packet.data);
    return out;
  }

  Future<void> run() async {
    try {
      debug('UDP transformer started. mode=${_mode == MODE_NEO_TO_LOCAL ? 'NEO_TO_LOCAL' : 'LOCAL_TO_NEO'}'
          ', localTarget=$_localHost:$_localPort');
      if (_mode == MODE_NEO_TO_LOCAL) {
        await _transferDataToLocalServer();
      } else {
        await _transferDataToNeoServer();
      }
    } catch (e) {
      debugException(e);
    } finally {
      debug('UDP transformer finished.');
    }
  }

  static Future<InternetAddress> _resolveLocalAddress(String host) async {
    final trimmed = host.trim();
    if (trimmed == 'localhost') {
      return InternetAddress.loopbackIPv4;
    }
    final parsed = InternetAddress.tryParse(trimmed);
    if (parsed != null) return parsed;
    final addresses = await InternetAddress.lookup(trimmed);
    if (addresses.isEmpty) {
      throw NeoLinkIOException('Unable to resolve local UDP target host: $host');
    }
    return addresses.first;
  }

  Future<void> _transferDataToNeoServer() async {
    try {
      await for (final event in _plainSocket) {
        if (event != RawSocketEvent.read) continue;
        Datagram? incomingPacket;
        while ((incomingPacket = _plainSocket.receive()) != null) {
          final packet = DatagramPacket(incomingPacket!.data, incomingPacket.address, incomingPacket.port);
          final serializedData = serializeDatagramPacket(packet);
          debug('Forwarding UDP packet from local service to NeoProxyServer. '
              'source=${packet.address.address}:${packet.port}, payloadBytes=${packet.length}, '
              'serializedBytes=${serializedData.length}');
          await _secureSocket.sendBytes(serializedData);
          _emitTraffic(packet.length);
        }
      }
    } catch (e) {
      debugException(e);
    }
  }

  Future<void> _transferDataToLocalServer() async {
    try {
      final localAddress = await _resolveLocalAddress(_localHost);
      while (true) {
        final data = await _secureSocket.receiveBytes();
        if (data == null) break;
        debug('Received UDP frame from NeoProxyServer. serializedBytes=${data.length}');
        final datagramPacket = deserializeToDatagramPacket(
          data,
          debugEnabled: _debugEnabled,
          debugSink: _emitDebug,
        );
        if (datagramPacket != null) {
          _plainSocket.send(datagramPacket.data, localAddress, _localPort);
          _emitTraffic(datagramPacket.length);
          debug('Forwarded UDP packet to local service. target=$_localHost:$_localPort, '
              'payloadBytes=${datagramPacket.length}');
        }
      }
    } catch (e) {
      debugException(e);
    }
  }

  void debug(String message) {
    if (!_debugEnabled) return;
    _emitDebug(message, null);
  }

  void debugException(Object? error) {
    if (!_debugEnabled || error == null) return;
    _emitDebug(null, error);
  }

  void _emitDebug(String? message, Object? cause) {
    try {
      _debugSink(message, cause);
    } catch (_) {
      // Debug callbacks are observational and must not disturb forwarding.
    }
  }

  void _emitTraffic(int bytes) {
    if (bytes <= 0) return;
    try {
      _trafficSink(bytes);
    } catch (_) {
      // Traffic callbacks are observational and must not disturb forwarding.
    }
  }
}
