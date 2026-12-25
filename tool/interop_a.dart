import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:neolink_api/neolink_api.dart';

Future<void> main(List<String> args) async {
  final defaultDir =
      '${Directory.systemTemp.path}${Platform.pathSeparator}nlinterop';
  final dir = args.isNotEmpty
      ? args.first
      : Platform.environment['NEOLINK_INTEROP_DIR'] ?? defaultDir;
  final pathSeparator = Platform.pathSeparator;
  final classpath = <String>[
    '$dir${pathSeparator}ceroxe-core-shared-2.0.2.jar',
    '$dir${pathSeparator}neolinkapi-desktop-7.2.4.jar',
    '$dir${pathSeparator}neolinkapi-shared-7.2.4.jar',
    dir,
  ].join(Platform.isWindows ? ';' : ':');
  final process = await Process.start(
    'java',
    <String>['-Dfile.encoding=UTF-8', '-cp', classpath, 'FakeNps'],
    workingDirectory: dir,
  );
  final portsCompleter = Completer<List<int>>();
  final resultCompleter = Completer<String>();
  process.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .listen((line) {
    stdout.writeln('[java] $line');
    if (line.startsWith('PORTS ')) {
      portsCompleter.complete(line.split(' ').skip(1).map(int.parse).toList());
    }
    if (line.contains('RESULT ') && !resultCompleter.isCompleted) {
      resultCompleter.complete(line.contains('RESULT OK') ? 'OK' : 'FAIL');
    }
  });
  process.stderr
      .transform(utf8.decoder)
      .listen((chunk) => stderr.write('[java-err] $chunk'));

  final ports =
      await portsCompleter.future.timeout(const Duration(seconds: 10));
  final cfg = NeoLinkCfg('127.0.0.1', ports[0], ports[1], 'key', ports[2])
    ..tcpEnabled = true
    ..udpEnabled = false
    ..debugMsg = true
    ..heartBeatPacketDelay = 60000;
  final api = NeoLinkAPI(cfg)
    ..debugSink = (message, cause) {
      if (message != null) stdout.writeln('[dart-debug] $message');
    }
    ..onConnect = ((protocol, source, target) =>
        stdout.writeln('[dart] connect $protocol $source -> $target'))
    ..onDisconnect = ((protocol, source, target) =>
        stdout.writeln('[dart] disconnect $protocol $source -> $target'))
    ..onTraffic = ((protocol, direction, bytes) =>
        stdout.writeln('[dart] traffic $protocol $direction $bytes'));

  final startFuture = api.start();
  String result;
  try {
    result = await resultCompleter.future.timeout(const Duration(seconds: 15));
  } catch (e) {
    result = 'TIMEOUT';
  }
  await api.close();
  await startFuture.timeout(const Duration(seconds: 5), onTimeout: () {});
  try {
    await process.exitCode.timeout(const Duration(seconds: 3));
  } catch (_) {
    process.kill();
  }
  stdout.writeln('INTEROP_A_RESULT=$result');
  exit(result == 'OK' ? 0 : 1);
}
