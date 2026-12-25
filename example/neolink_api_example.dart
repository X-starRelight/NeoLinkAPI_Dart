import 'dart:async';
import 'dart:io';

import 'package:neolink_api/neolink_api.dart';

/// Minimal host-application usage example for the `neolink_api` library.
///
/// This is not a standalone client application. It only demonstrates how a
/// host calls the public API and is compiled to kernel by CI as a smoke test.
/// Replace the placeholder node address, ports and key before running it.
Future<void> main() async {
  final cfg = NeoLinkCfg(
    'node.example.com', // remoteDomainName
    44801, // hookPort
    44802, // hostConnectPort
    'your-key', // key
    25565, // localPort
  )
    ..tcpEnabled = true
    ..udpEnabled = false
    ..ppv2Enabled = false
    ..heartBeatPacketDelay = 1000
    ..debugMsg = false;

  final api = NeoLinkAPI(cfg)
    ..setOnStateChanged((state) => stdout.writeln('state=$state'))
    ..setOnError(
      (message, cause) => stdout.writeln('error=$message cause=$cause'),
    )
    ..setOnServerMessage((message) => stdout.writeln('server=$message'))
    ..setOnConnect(
      (protocol, source, target) =>
          stdout.writeln('connect $protocol $source -> $target'),
    )
    ..setOnDisconnect(
      (protocol, source, target) =>
          stdout.writeln('disconnect $protocol $source -> $target'),
    )
    ..setOnTraffic(
      (protocol, direction, bytes) =>
          stdout.writeln('traffic $protocol $direction $bytes'),
    );

  // start() stays pending until the tunnel stops, so do not await it before
  // waiting for the server to announce a public tunnel address.
  final startFuture = api.start();
  unawaited(
    startFuture.then<void>(
      (_) => stdout.writeln('start() completed; tunnel stopped.'),
      onError: (Object error, StackTrace stackTrace) {
        stderr.writeln('tunnel stopped with error: $error');
      },
    ),
  );

  try {
    final tunAddr = await Future.any<String>(<Future<String>>[
      api.getTunAddr(),
      startFuture.then<String>((_) {
        throw StateError('Tunnel stopped before announcing an address.');
      }),
    ]).timeout(const Duration(seconds: 30));
    stdout.writeln('tunAddr=$tunAddr updateUrl=${api.updateUrl}');
  } catch (e) {
    stderr.writeln('Tunnel example stopped: $e');
  } finally {
    await api.close();
    try {
      await startFuture;
    } catch (_) {
      // The failure has already been reported by the handler above.
    }
  }
}
