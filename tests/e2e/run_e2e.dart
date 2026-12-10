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
  final receiverPort = receiverState['localPort'] as int;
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
      'peerPort': (senderState['localPort'] as int).toString(),
    });
  }

  await sender.call({
    'action': 'start',
    'transport': transport,
    'mode': 'Transmit',
    'payload': payload,
    'peerAddress': receiverAddress,
    'peerPort': receiverPort.toString(),
  });

  if (transport == 'bluetooth' && sender.name == 'android') {
    await receiver.call({
      'action': 'start',
      'transport': transport,
      'mode': 'Receive',
      'peerAddress': senderAddress,
      'peerPort': (senderState['localPort'] as int).toString(),
    });
  }

  await waitFor('$transport receiver frame at ${receiver.name}', () async {
    final state = await receiver.call({'action': 'state'});
    final logs = (state['logs'] as List).cast<String>();
    return logs.any((line) => line.contains('[Network] Received frame'));
  });
  if (transport == 'bluetooth') {
    final android = sender.name == 'android' ? sender : receiver;
    await android.call({'action': 'restart_bluetooth'});
    await Future<void>.delayed(const Duration(seconds: 3));
    final endpoints = await Future.wait([
      sender.call({'action': 'state'}),
      receiver.call({'action': 'state'}),
    ]);
    if (!endpoints.every(
      (state) => state['streaming'] == true && state['comm'] == 2,
    )) {
      throw StateError(
        'Bluetooth endpoints did not remain active after relay restart: '
        '$endpoints',
      );
    }
  }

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

Future<void> verifyMigration(
  Endpoint sender,
  Endpoint receiver,
  String senderName,
) async {
  final receiverState = await receiver.call({'action': 'state'});
  final receiverAddress = (receiverState['localAddresses'] as List)
      .cast<String>()
      .firstWhere((address) => address.startsWith('192.168.1.'));
  final senderState = await sender.call({'action': 'state'});
  final senderAddress = (senderState['localAddresses'] as List)
      .cast<String>()
      .firstWhere((address) => address.startsWith('192.168.1.'));

  await receiver.call({
    'action': 'start',
    'transport': 'wifi',
    'mode': 'Receive',
    'peerAddress': senderAddress,
    'peerPort': (senderState['localPort'] as int).toString(),
  });
  await sender.call({
    'action': 'start',
    'transport': 'wifi',
    'mode': 'Transmit',
    'payload': 'MLRC-E2E-MIGRATE-$senderName',
    'peerAddress': receiverAddress,
    'peerPort': (receiverState['localPort'] as int).toString(),
  });
  await waitFor('pre-migration Wi-Fi frame', () async {
    final state = await receiver.call({'action': 'state'});
    return (state['receivedFrameCount'] as int) > 0;
  });
  await sender.call({
    'action': 'migrate',
    'target_comm': '1',
    'payload': 'MLRC-E2E-MIGRATE-$senderName-POST',
  });
  await waitFor('USB receiver migration', () async {
    final receiverAfter = await receiver.call({'action': 'state'});
    final senderAfter = await sender.call({'action': 'state'});
    return receiverAfter['comm'] == 1 && senderAfter['comm'] == 1;
  });
  for (var index = 0; index < 20; index += 1) {
    await sender.call({
      'action': 'inject',
      'payload':
          'MLRC-E2E-MIGRATED-$senderName-$index'
          '${List.filled(512, 'x').join()}',
    });
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  final migratedReceiver = await receiver.call({'action': 'state'});
  if ((migratedReceiver['receivedFrameCount'] as int) < 10) {
    throw StateError(
      'Receiver did not keep receiving after $senderName migration',
    );
  }
  await stopBoth(sender, receiver);
}

Future<void> verifyUsbToBluetoothMigration(
  Endpoint sender,
  Endpoint receiver,
  String senderName,
) async {
  await receiver.call({
    'action': 'start',
    'transport': 'usb',
    'mode': 'Receive',
  });
  await sender.call({
    'action': 'start',
    'transport': 'usb',
    'mode': 'Transmit',
    'payload': 'MLRC-E2E-USB-BT-$senderName',
  });
  await waitFor('pre-migration USB frame', () async {
    final state = await receiver.call({'action': 'state'});
    return (state['receivedFrameCount'] as int) > 0;
  });

  await sender.call({
    'action': 'migrate',
    'target_comm': '2',
    'payload': 'MLRC-E2E-USB-BT-$senderName-POST',
  });
  await waitFor('USB to Bluetooth receiver migration', () async {
    final states = await Future.wait([
      sender.call({'action': 'state'}),
      receiver.call({'action': 'state'}),
    ]);
    return states.every(
      (state) => state['streaming'] == true && state['comm'] == 2,
    );
  }, timeout: const Duration(seconds: 30));

  final deadline = DateTime.now().add(const Duration(seconds: 30));
  var sequence = 0;
  while (DateTime.now().isBefore(deadline)) {
    await sender.call({
      'action': 'inject',
      'payload':
          'MLRC-E2E-USB-BT-$senderName-$sequence'
          '${List.filled(1024, 'x').join()}',
    });
    sequence += 1;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  final migrated = await receiver.call({'action': 'state'});
  if (migrated['streaming'] != true ||
      migrated['comm'] != 2 ||
      (migrated['receivedFrameCount'] as int) < 30) {
    throw StateError(
      '$senderName USB -> Bluetooth migration did not sustain delivery: '
      '$migrated',
    );
  }
  await stopBoth(sender, receiver);
}

Future<String> resolveAdb() async {
  final localAppData = Platform.environment['LOCALAPPDATA'];
  if (localAppData != null) {
    final candidate = '$localAppData\\Android\\Sdk\\platform-tools\\adb.exe';
    if (await File(candidate).exists()) return candidate;
  }
  return 'adb';
}

Future<void> setAndroidWifi(bool enabled) async {
  final result = await Process.run(await resolveAdb(), [
    'shell',
    'svc',
    'wifi',
    enabled ? 'enable' : 'disable',
  ]);
  if (result.exitCode != 0) {
    throw StateError(
      'Could not ${enabled ? 'enable' : 'disable'} Android Wi-Fi: '
      '${result.stderr}',
    );
  }
}

bool hasVerifiedCluster(
  Map<String, dynamic> state,
  Iterable<String> requiredTransportFragments,
) {
  return (state['devices'] as List).any((value) {
    final device = value as Map;
    final channels = (device['channels'] as List).cast<Map>();
    final nodeIds = channels
        .map((channel) => channel['nodeId']?.toString())
        .whereType<String>()
        .toSet();
    if (nodeIds.length != 1 || nodeIds.single != device['key']) return false;
    return requiredTransportFragments.every(
      (fragment) => channels.any(
        (channel) =>
            channel['transport'].toString().contains(fragment) &&
            channel['nodeId'] != null,
      ),
    );
  });
}

bool hasVerifiedBluetoothMerge(Map<String, dynamic> state) {
  return (state['devices'] as List).any((value) {
    final device = value as Map;
    final channels = (device['channels'] as List).cast<Map>();
    final verified = channels
        .where((channel) => channel['nodeId'] != null)
        .toList();
    final nodeIds = verified
        .map((channel) => channel['nodeId'].toString())
        .toSet();
    if (nodeIds.length != 1 || nodeIds.single != device['key']) return false;
    final transports = verified
        .map((channel) => channel['transport'].toString())
        .toList();
    return transports.any((value) => value.contains('Bluetooth')) &&
        transports.any(
          (value) => value.contains('Wi-Fi') || value.contains('USB'),
        );
  });
}

Future<void> verifyRealWifiFailureFallback(
  Endpoint sender,
  Endpoint receiver,
  String senderName,
) async {
  final senderState = await sender.call({'action': 'state'});
  final receiverState = await receiver.call({'action': 'state'});
  final senderAddress = (senderState['localAddresses'] as List)
      .cast<String>()
      .firstWhere((address) => address.startsWith('192.168.1.'));
  final receiverAddress = (receiverState['localAddresses'] as List)
      .cast<String>()
      .firstWhere((address) => address.startsWith('192.168.1.'));
  final senderPort = senderState['localPort'] as int;
  final receiverPort = receiverState['localPort'] as int;

  try {
    await receiver.call({
      'action': 'start',
      'transport': 'wifi',
      'mode': 'Receive',
      'peerAddress': senderAddress,
      'peerPort': senderPort.toString(),
    });
    await sender.call({
      'action': 'start',
      'transport': 'wifi',
      'mode': 'Transmit',
      'payload': 'MLRC-E2E-OUTAGE-$senderName',
      'peerAddress': receiverAddress,
      'peerPort': receiverPort.toString(),
    });
    await waitFor('$senderName Wi-Fi session before outage', () async {
      final state = await receiver.call({'action': 'state'});
      return (state['receivedFrameCount'] as int) > 0;
    });

    await setAndroidWifi(false);
    await waitFor('$senderName Wi-Fi outage fallback to USB', () async {
      final states = await Future.wait([
        sender.call({'action': 'state'}),
        receiver.call({'action': 'state'}),
      ]);
      return states.every(
        (state) => state['streaming'] == true && state['comm'] == 1,
      );
    }, timeout: const Duration(seconds: 30));

    final deadline = DateTime.now().add(const Duration(seconds: 30));
    var sequence = 0;
    while (DateTime.now().isBefore(deadline)) {
      await sender.call({
        'action': 'inject',
        'payload':
            'MLRC-E2E-OUTAGE-$senderName-$sequence'
            '${List.filled(1024, 'x').join()}',
      });
      sequence += 1;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    final recovered = await receiver.call({'action': 'state'});
    if (recovered['streaming'] != true ||
        recovered['comm'] != 1 ||
        (recovered['receivedFrameCount'] as int) < 30) {
      throw StateError(
        '$senderName fallback did not sustain USB delivery: $recovered',
      );
    }
  } finally {
    await setAndroidWifi(true);
    await stopBoth(sender, receiver);
  }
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
  final transports = arguments.length >= 3
      ? arguments[2].split(',').map((value) => value.trim()).toList()
      : ['wifi', 'usb', 'bluetooth'];
  final fullMatrix = {
    'wifi',
    'usb',
    'bluetooth',
  }.every(transports.toSet().contains);
  final durationSeconds = arguments.length == 4 ? int.parse(arguments[3]) : 30;
  var initialIdentityClustering = false;
  var bluetoothIdentityClustering = false;
  try {
    await setAndroidWifi(true);
    await Future<void>.delayed(const Duration(seconds: 8));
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
      if (!states.every((state) => (state['peers'] as List).isNotEmpty)) {
        return false;
      }
      return !fullMatrix ||
          states.every(
            (state) => hasVerifiedCluster(state, const ['Wi-Fi', 'USB']),
          );
    });
    if (fullMatrix) {
      stdout.writeln('identity clustering: PASS (device has Wi-Fi + USB)');
      initialIdentityClustering = true;
    }

    final results = <Map<String, Object>>[];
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
      if (transport == 'bluetooth') {
        final states = await Future.wait([
          windows.call({'action': 'state'}),
          android.call({'action': 'state'}),
        ]);
        for (final state in states) {
          final mergedBluetooth = hasVerifiedBluetoothMerge(state);
          if (!mergedBluetooth) {
            throw StateError(
              'Bluetooth identity did not merge into the known peer device: '
              '${state['devices']}',
            );
          }
        }
        stdout.writeln(
          'identity clustering: PASS (Bluetooth joined the known peer)',
        );
        bluetoothIdentityClustering = true;
      }
      stdout.writeln('$transport bidirectional: PASS');
    }
    if (transports.contains('wifi') && transports.contains('usb')) {
      await verifyMigration(windows, android, 'WINDOWS');
      await verifyMigration(android, windows, 'ANDROID');
      stdout.writeln(
        'coordinated Wi-Fi -> USB migration: PASS both directions',
      );
    }
    if (transports.contains('usb') && transports.contains('bluetooth')) {
      await verifyUsbToBluetoothMigration(
        windows,
        android,
        'WINDOWS-TO-ANDROID',
      );
      await verifyUsbToBluetoothMigration(
        android,
        windows,
        'ANDROID-TO-WINDOWS',
      );
      stdout.writeln(
        'coordinated USB -> Bluetooth migration: PASS both directions',
      );
    }
    if (transports.contains('wifi') && transports.contains('usb')) {
      await verifyRealWifiFailureFallback(
        windows,
        android,
        'WINDOWS-TO-ANDROID',
      );
      await verifyRealWifiFailureFallback(
        android,
        windows,
        'ANDROID-TO-WINDOWS',
      );
      stdout.writeln(
        'real Wi-Fi outage -> USB fallback: PASS both directions (30s each)',
      );
    }
    final report = <String, dynamic>{
      'generatedAt': DateTime.now().toUtc().toIso8601String(),
      'identityClustering': {
        'wifiUsb': initialIdentityClustering,
        'bluetoothJoinedKnownPeer': bluetoothIdentityClustering,
      },
      'migration': {
        'wifiToUsb': transports.contains('wifi') && transports.contains('usb'),
        'usbToBluetooth':
            transports.contains('usb') && transports.contains('bluetooth'),
      },
      'failureRecovery': {
        'wifiOffToUsb':
            transports.contains('wifi') && transports.contains('usb'),
      },
      'results': results,
    };
    final json = const JsonEncoder.withIndent('  ').convert(report);
    stdout.writeln(json);
    final directory = Directory('tests/e2e/results')
      ..createSync(recursive: true);
    File(
      '${directory.path}/${fullMatrix ? 'latest.json' : 'latest-targeted.json'}',
    ).writeAsStringSync('$json\n');
  } finally {
    await stopBoth(windows, android);
    windows.service.dispose();
    android.service.dispose();
  }
}
