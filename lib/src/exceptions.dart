// ignore_for_file: use_super_parameters
import 'dart:io';

/// Base I/O exception used by the Dart port.
///
/// Dart's [IOException] is an interface-like class and cannot be extended from
/// another library, so this class implements it instead.
class NeoLinkIOException implements IOException {
  final String message;
  final Object? cause;

  NeoLinkIOException(this.message, [this.cause]);

  @override
  String toString() =>
      cause == null ? 'NeoLinkIOException: $message' : 'NeoLinkIOException: $message (cause: $cause)';
}

/// Thrown when a socket read/write times out.
///
/// [partialBytes] records how many bytes of the current logical read had
/// already been consumed before the timeout fired.
class NeoLinkTimeoutException extends NeoLinkIOException {
  final int partialBytes;

  NeoLinkTimeoutException(String message, [this.partialBytes = 0, Object? cause]) : super(message, cause);
}

/// Thrown when the peer closes the connection before the expected bytes arrive.
class NeoLinkEOFException extends NeoLinkIOException {
  final int partialBytes;

  NeoLinkEOFException(String message, [this.partialBytes = 0]) : super(message);
}

/// Base class for "server rejected the API version" failures.
class UnsupportedVersionException implements Exception {
  final String serverResponse;

  UnsupportedVersionException(this.serverResponse);

  String get message => 'NeoProxyServer does not support this NeoLinkAPI version: $serverResponse';

  @override
  String toString() => '$runtimeType: $message';
}

/// Server alias mirroring `UnSupportHostVersionException`.
class UnSupportHostVersionException extends UnsupportedVersionException {
  UnSupportHostVersionException(super.serverResponse);
}

/// Base class for "server rejected the access key" failures.
class NoSuchKeyException implements Exception {
  final String serverResponse;

  NoSuchKeyException(this.serverResponse);

  String get message => 'NeoProxyServer rejected the access key: $serverResponse';

  @override
  String toString() => '$runtimeType: $message';
}

/// Server alias for an outdated key.
class OutDatedKeyException extends NoSuchKeyException {
  OutDatedKeyException(super.serverResponse);
}

/// Server alias for an unrecognized key.
class UnRecognizedKeyException extends NoSuchKeyException {
  UnRecognizedKeyException(super.serverResponse);
}

/// The server reported that no network flow remains.
class NoMoreNetworkFlowException implements Exception {
  static const String defaultServerResponse = 'NeoProxyServer reported that no network flow remains.';

  final String serverResponse;

  NoMoreNetworkFlowException([String? serverResponse])
      : serverResponse = serverResponse ?? defaultServerResponse;

  String get message => 'NeoProxyServer terminated the tunnel because no network flow remains: $serverResponse';

  @override
  String toString() => '$runtimeType: $message';
}

/// The server cannot allocate the requested port.
class NoMorePortException implements IOException {
  final String serverResponse;

  NoMorePortException(this.serverResponse);

  String get message => 'NeoProxyServer cannot allocate the requested port: $serverResponse';

  @override
  String toString() => 'NoMorePortException: $message';
}

/// The requested node's remote port quota is occupied.
class PortOccupiedException implements IOException {
  final String serverResponse;

  PortOccupiedException(this.serverResponse);

  String get message =>
      'NeoProxyServer rejected the requested node because the remote port quota is occupied: $serverResponse';

  @override
  String toString() => 'PortOccupiedException: $message';
}
