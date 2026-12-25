/// NeoLinkAPI tunnel lifecycle state.
enum NeoLinkState {
  /// No tunnel is active and all API-owned resources have been released.
  stopped,

  /// The control connection is being established and the startup handshake is
  /// not yet complete.
  starting,

  /// The startup handshake completed and the tunnel is listening for server
  /// commands.
  running,

  /// A caller requested shutdown and the API is closing sockets, heartbeat
  /// checks, and transfer workers.
  stopping,

  /// The tunnel hit a terminal runtime failure. A following [stopped] event
  /// means cleanup has completed.
  failed,
}

/// Transport protocol used by forwarded connections.
enum TransportProtocol { tcp, udp }

/// Direction of forwarded business traffic.
enum TrafficDirection { neoToLocal, localToNeo }

/// Callback for forwarded connection lifecycle events.
typedef ConnectionEventHandler = void Function(
  TransportProtocol protocol,
  NeoLinkAddress source,
  NeoLinkAddress target,
);

/// Callback for forwarded business traffic.
typedef TrafficEventHandler = void Function(
  TransportProtocol protocol,
  TrafficDirection direction,
  int bytes,
);

/// Unresolved host/port pair replacing Java's `InetSocketAddress`.
class NeoLinkAddress {
  final String host;
  final int port;

  const NeoLinkAddress(this.host, this.port);

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is NeoLinkAddress && other.host == host && other.port == port);

  @override
  int get hashCode => Object.hash(host, port);

  @override
  String toString() => '$host:$port';
}
