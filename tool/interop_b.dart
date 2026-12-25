import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:neolink_api/neolink_api.dart';

Future<void> main() async {
  final hookServer = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
  final transferServer = await SecureServerSocket.bind(0, address: InternetAddress.loopbackIPv4);
  final localServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
  final resultCompleter = Completer<bool>();

  final localAccepted = Completer<void>();
  localServer.listen((socket) {
    if (!localAccepted.isCompleted) localAccepted.complete();
    socket.listen((data) {
      socket.add(data);
    }, onDone: socket.destroy, onError: (_) => socket.destroy());
  });

  unawaited(() async {
    try {
      final hook = await hookServer.accept();
      final handshake = await hook.receiveStr(3000);
      stdout.writeln('HANDSHAKE $handshake');
      await hook.sendStr('Connection build up successfully');
      await hook.sendStr(':>sendSocketTCP;interop-java;198.51.100.7:5555');
      try {
        while (await hook.receiveStr(5000) != null) {}
      } catch (_) {}
      await hook.close();
    } catch (e) {
      stdout.writeln('HOOK_ERROR $e');
    }
  }());

  unawaited(() async {
    try {
      final transfer = await transferServer.accept();
      final handshake = await transfer.receiveStr(3000);
      stdout.writeln('TRANSFER $handshake');
      final payload = Uint8List.fromList(List<int>.generate(24, (i) => i + 1));
      await transfer.sendBytes(payload);
      final echoed = await transfer.receiveBytes(3000);
      final ok = echoed != null && _equal(echoed, payload);
      stdout.writeln('ECHO ${echoed?.length} RESULT ${ok ? 'OK' : 'FAIL'}');
      if (!resultCompleter.isCompleted) resultCompleter.complete(ok);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await transfer.close();
    } catch (e) {
      stdout.writeln('TRANSFER_ERROR $e');
      if (!resultCompleter.isCompleted) resultCompleter.complete(false);
    }
  }());

  stdout.writeln('PORTS ${hookServer.localPort} ${transferServer.localPort} ${localServer.port}');
  await stdout.flush();
  final ok = await resultCompleter.future.timeout(const Duration(seconds: 20), onTimeout: () => false);
  await hookServer.close();
  await transferServer.close();
  await localServer.close();
  stdout.writeln('INTEROP_B_SERVER_RESULT=${ok ? 'OK' : 'FAIL'}');
  exit(ok ? 0 : 1);
}

bool _equal(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}
