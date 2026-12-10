import 'dart:convert';
import 'dart:io';

import 'package:vm_service/vm_service_io.dart';
import 'package:vm_service/vm_service.dart';

const extensionName = 'ext.mlrc.e2e';

class Endpoint {
  Endpoint(this.name, this.service, this.isolateId);

  final String name;
  final VmService service;
  final String isolateId;

  Future<Map<String, dynamic>> call(Map<String, String> arguments) async {
    final response = await service.callServiceExtension(
      extensionName,
      isolateId: isolateId,
      args: arguments,
    );
    final body = response.json ?? const <String, dynamic>{};
    final value = body['result'] ?? body['extensionData'] ?? body;
    if (value is String) {
      return jsonDecode(value) as Map<String, dynamic>;
    }
    return Map<String, dynamic>.from(value as Map);
  }
}

Future<Endpoint> connect(String name, String httpUri) async {
  final uri = Uri.parse(httpUri);
  final wsUri = uri.replace(
    scheme: uri.scheme == 'https' ? 'wss' : 'ws',
    path: '${uri.path}ws',
  );
  final service = await vmServiceConnectUri(wsUri.toString());
  final vm = await service.getVM();
  final isolate = vm.isolates!.first;
  return Endpoint(name, service, isolate.id!);
}

Future<void> waitFor(
  String description,
  Future<bool> Function() condition, {
  Duration timeout = const Duration(seconds: 20),
}) async {
  final deadline = DateTime.now().add(timeout);
  while (DateTime.now().isBefore(deadline)) {
    if (await condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }
  throw StateError('Timed out waiting for $description');
}

Future<void> stopBoth(Endpoint windows, Endpoint android) async {
  await Future.wait([
    windows.call({'action': 'stop'}),
    android.call({'action': 'stop'}),
  ]);
  await Future<void>.delayed(const Duration(milliseconds: 1500));
}

Future<int> verifyDirection(
  Endpoint sender,
  Endpoint receiver,
  String transport,
  String payload,
  int durationSeconds,
) async {
  final receiverState = await receiver.call({'action': 'state'});
  final receiverAddress = (receiverState['localAddresses'] as List)
      .cast<String>()
      .firstWhere((address) => address.startsWith('192.168.1.'));
  final senderState = await sender.call({'action': 'state'});
  final senderAddress = (senderState['localAddresses'] as List)
      .cast<String>()
      .firstWhere((address) => address.startsWith('192.168.1.'));
  if (!(transport == 'bluetooth' && sender.name == 'android')) {
    await receiver.call({
      'action': 'start',
      'transport': transport,
      'mode': 'Receive',
      'peerAddress': senderAddress,
    });
  }

  await sender.call({
    'action': 'start',
    'transport': transport,
    'mode': 'Transmit',
    'payload': payload,
    'peerAddress': receiverAddress,
  });

  if (transport == 'bluetooth' && sender.name == 'android') {
    await receiver.call({
      'action': 'start',
      'transport': transport,
      'mode': 'Receive',
      'peerAddress': senderAddress,
    });
  }

  await waitFor('$transport receiver frame at ${receiver.name}', () async {
    final state = await receiver.call({'action': 'state'});
    final logs = (state['logs'] as List).cast<String>();
    return logs.any((line) => line.contains('[Network] Received frame'));
  });

  final deadline = DateTime.now().add(Duration(seconds: durationSeconds));
  var sequence = 0;
  while (DateTime.now().isBefore(deadline)) {
    final prefix = '$payload-$sequence';
    final testPayload =
        prefix + List.filled(16 * 1024 - prefix.length, 'x').join();
    await sender.call({'action': 'inject', 'payload': testPayload});
    sequence += 1;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  final finalState = await receiver.call({'action': 'state'});
  final frames = finalState['receivedFrameCount'] as int;
  final logs = (finalState['logs'] as List).cast<String>();
  if (finalState['streaming'] != true) {
    throw StateError(
      '$transport receiver stopped before $durationSeconds seconds',
    );
  }
  if (logs.any((line) => line.contains('session failed'))) {
    throw StateError('$transport receiver reported a transport failure: $logs');
  }
  if (frames < 30) {
    throw StateError(
      '$transport receiver only received $frames frames in '
      '$durationSeconds seconds',
    );
  }
  await stopBoth(sender, receiver);
  return frames;
}

Future<void> main(List<String> arguments) async {
  if (arguments.length < 2 || arguments.length > 4) {
    stderr.writeln(
      'Usage: dart --packages=screen_mirror/.dart_tool/package_config.json '
      'tests/e2e/run_e2e.dart <windows-vm-http-uri> <android-vm-http-uri> '
      '[wifi,usb,bluetooth] [duration-seconds]',
    );
    exitCode = 64;
    return;
  }

  final windows = await connect('windows', arguments[0]);
  final android = await connect('android', arguments[1]);
  try {
    await Future.wait([
      windows.call({'action': 'discover'}),
      android.call({'action': 'discover'}),
    ]);
    await waitFor('peers to be discovered', () async {
      final states = await Future.wait([
        windows.call({'action': 'state'}),
        android.call({'action': 'state'}),
      ]);
      stdout.writeln(
        'discovery: windows=${states[0]['peers']} android=${states[1]['peers']}',
      );
      return states.every((state) => (state['peers'] as List).isNotEmpty);
    });

    final durationSeconds = arguments.length == 4
        ? int.parse(arguments[3])
        : 30;
    final results = <Map<String, Object>>[];
    final transports = arguments.length == 3
        ? arguments[2].split(',').map((value) => value.trim()).toList()
        : arguments.length == 4
        ? arguments[2].split(',').map((value) => value.trim()).toList()
        : ['wifi', 'usb', 'bluetooth'];
    for (final transport in transports) {
      final windowsToAndroidFrames = await verifyDirection(
        windows,
        android,
        transport,
        'MLRC-E2E-$transport-WIN-TO-ANDROID',
        durationSeconds,
      );
      results.add({
        'transport': transport,
        'direction': 'windows->android',
        'result': 'PASS',
        'durationSeconds': durationSeconds,
        'receivedFrames': windowsToAndroidFrames,
      });

      final androidToWindowsFrames = await verifyDirection(
        android,
        windows,
        transport,
        'MLRC-E2E-$transport-ANDROID-TO-WIN',
        durationSeconds,
      );
      results.add({
        'transport': transport,
        'direction': 'android->windows',
        'result': 'PASS',
        'durationSeconds': durationSeconds,
        'receivedFrames': androidToWindowsFrames,
      });
      stdout.writeln('$transport bidirectional: PASS');
    }
    final report = <String, dynamic>{
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'results': results,
    };
    final json = const JsonEncoder.withIndent('  ').convert(report);
    stdout.writeln(json);
    final directory = Directory('tests/e2e/results')
      ..createSync(recursive: true);
    File('${directory.path}/latest.json').writeAsStringSync('$json\n');
  } finally {
    await stopBoth(windows, android);
    windows.service.dispose();
    android.service.dispose();
  }
}
