/// Sink for diagnostic messages/errors emitted by transformers.
typedef TransformerDebugSink = void Function(String? message, Object? cause);

/// Sink for forwarded business payload byte counts.
typedef TrafficSink = void Function(int bytes);
