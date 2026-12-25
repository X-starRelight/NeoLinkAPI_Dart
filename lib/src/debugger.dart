/// Process-wide debug facility mirroring Java's `Debugger`.
class Debugger {
  static bool enabled = const bool.fromEnvironment('neolink.debug', defaultValue: false);

  static void Function(String? message, Object? cause) sink = _writeToConsole;

  static void setEnabled(bool value) => enabled = value;

  static void setSink(void Function(String? message, Object? cause) value) => sink = value;

  static void resetSink() => sink = _writeToConsole;

  /// Emits unconditionally to the configured sink; exceptions from the sink are
  /// swallowed so diagnostics can never disturb the tunnel.
  static void emit(String? message, Object? cause) {
    try {
      sink(message, cause);
    } catch (_) {
      // Debug logging must never affect the tunnel or the host process.
    }
  }

  /// Emits when [enabled] is true.
  static void debugOperation(String? message, [Object? cause]) {
    if (!enabled) return;
    emit(message, cause);
  }

  static void _writeToConsole(String? message, Object? cause) {
    if (message != null) {
      print('[NeoLinkAPI DEBUG] $message');
    }
    if (cause != null) {
      print('[NeoLinkAPI DEBUG] $cause');
    }
  }
}
