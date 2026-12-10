import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';

import 'peer_identity.dart';

class DiscoveredNode {
  const DiscoveredNode({
    required this.id,
    required this.address,
    required this.transport,
    required this.port,
    this.status = 'available',
    this.allAddresses = const [],
    this.nodeId,
    this.displayName,
  });

  final String id;
  final String address;
  final String transport;
  final int port;
  final String status;
  final List<String> allAddresses;
  final String? nodeId;
  final String? displayName;

  String get peerKey =>
      nodeId ?? 'unresolved:$transport:$address:${displayName ?? id}';

  DiscoveredNode withIdentity(PeerIdentityAnnouncement identity) =>
      DiscoveredNode(
        id: id,
        address: address,
        transport: transport,
        port: port,
        status: status,
        allAddresses: allAddresses,
        nodeId: identity.nodeId,
        displayName: identity.displayName,
      );
}

class PeerDevice {
  const PeerDevice({
    required this.key,
    required this.displayName,
    required this.channels,
  });

  final String key;
  final String displayName;
  final List<DiscoveredNode> channels;
}

List<PeerDevice> groupPeerNodes(List<DiscoveredNode> nodes) {
  final grouped = <String, List<DiscoveredNode>>{};
  for (final node in nodes) {
    grouped.putIfAbsent(node.peerKey, () => []).add(node);
  }

  return grouped.entries.map((entry) {
    final named = entry.value
        .where(
          (node) => node.displayName != null && node.displayName!.isNotEmpty,
        )
        .toList();
    return PeerDevice(
      key: entry.key,
      displayName: named.isEmpty
          ? entry.value.first.id
          : named.first.displayName!,
      channels: List<DiscoveredNode>.unmodifiable(entry.value),
    );
  }).toList();
}

List<DiscoveredNode> samePeerChannels(
  List<DiscoveredNode> nodes,
  String nodeId,
) => nodes.where((node) => node.nodeId == nodeId).toList();

String peerEndpointBindingKey(DiscoveredNode node) {
  if (node.transport.contains('Bluetooth')) {
    return 'bluetooth:${node.address.toUpperCase()}';
  }
  if (node.transport.contains('USB')) {
    return 'usb:adb-tunnel';
  }
  return 'presence:${node.address}:${node.port}';
}

DiscoveredNode applyPeerIdentityBinding(
  DiscoveredNode node,
  Map<String, PeerIdentityAnnouncement> bindings,
) {
  if (node.nodeId != null) return node;
  final binding = bindings[peerEndpointBindingKey(node)];
  return binding == null ? node : node.withIdentity(binding);
}

/// Preference score for IPv4 addresses advertised via mDNS (lower is better).
/// Peers can advertise several addresses; virtual adapters (WSL, Docker,
/// Hyper-V) and APIPA link-local addresses must lose to the real LAN address.
int _ipv4Preference(String address) {
  if (address.startsWith('169.254.')) {
    return 4;
  }

  if (address.startsWith('192.168.')) {
    return 0;
  }
  if (address.startsWith('10.')) {
    return 1;
  }
  if (RegExp(r'^172\.(1[6-9]|2[0-9]|3[01])\.').hasMatch(address)) {
    return 3;
  }
  return 2;
}

bool isLocalPeerAddress(String address, Set<String> localAddresses) =>
    localAddresses.contains(address);

/// Opens a short-lived TCP handshake to the peer's presence endpoint so a
/// wrong/unreachable advertised address fails fast with an actionable log
/// line instead of silently sending UDP frames into a black hole.
///
/// The handshake is only considered complete when the peer answers with the
/// exact [LocalPeerDiscovery.presenceGreeting]: a bare connect() can succeed
/// against the wrong thing (an `adb reverse` loopback is accepted by adbd
/// even when the path beyond the cable is dead; a foreign process could be
/// squatting the presence port), so the greeting proves an actual MLRC ACCS
/// presence listener sits behind the socket.
///
/// A peer can advertise several IPv4 addresses at once (a stale disconnected
/// adapter, a virtual NIC, plus the live Wi-Fi adapter). Candidates are probed
/// in advertised preference order and the first address that completes the
/// handshake is returned; the caller must use that address for the transport
/// session. Throws [SocketException] naming every failed candidate otherwise.
class PeerReachability {
  const PeerReachability({required this.address, required this.identity});

  final String address;
  final PeerIdentityAnnouncement identity;
}

Future<PeerReachability> verifyPeerReachability(
  DiscoveredNode peer, {
  Duration timeout = const Duration(seconds: 2),
}) async {
  final candidates = <String>[
    if (peer.allAddresses.isNotEmpty) ...peer.allAddresses else peer.address,
  ];
  final failures = <String>[];
  for (final candidate in candidates) {
    Socket? socket;
    try {
      socket = await Socket.connect(candidate, peer.port, timeout: timeout);
      final chunk = await socket.first.timeout(timeout);
      final identity = PeerIdentityAnnouncement.parse(
        utf8.decode(chunk, allowMalformed: true).trim(),
      );
      socket.destroy();
      return PeerReachability(address: candidate, identity: identity);
    } catch (error) {
      socket?.destroy();
      final text = error is FormatException
          ? '$candidate -> ${error.message}'
          : '$candidate -> ${_reachabilityErrorText(error)}';
      failures.add(text);
    }
  }
  throw SocketException(
    'No advertised address completed the presence handshake on port '
    '${peer.port}: ${failures.join('; ')}',
  );
}

Future<Map<String, dynamic>> sendPeerControlRequest(
  DiscoveredNode peer,
  Map<String, dynamic> request, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  final failures = <String>[];
  final candidates = peer.allAddresses.isEmpty
      ? [peer.address]
      : peer.allAddresses;
  for (final candidate in candidates) {
    Socket? socket;
    try {
      socket = await Socket.connect(candidate, peer.port, timeout: timeout);
      final lines = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );
      if (!await lines.moveNext().timeout(timeout)) {
        throw const SocketException(
          'presence endpoint closed without identity',
        );
      }
      final identity = PeerIdentityAnnouncement.parse(lines.current);
      if (peer.nodeId != null && peer.nodeId != identity.nodeId) {
        throw StateError(
          'control endpoint identifies a different node than $peer.nodeId',
        );
      }
      socket.writeln(jsonEncode({'magic': 'MLRC-CTRL/2', ...request}));
      await socket.flush();
      if (!await lines.moveNext().timeout(timeout)) {
        throw const SocketException('control endpoint closed without response');
      }
      final response = jsonDecode(lines.current);
      if (response is! Map || response['magic'] != 'MLRC-CTRL-ACK/2') {
        throw const FormatException('invalid control acknowledgement');
      }
      return Map<String, dynamic>.from(response);
    } catch (error) {
      failures.add('$candidate -> $error');
    } finally {
      await socket?.close();
    }
  }
  throw StateError(
    'No control endpoint for ${peer.displayName ?? peer.id} responded: '
    '${failures.join('; ')}',
  );
}

String _reachabilityErrorText(Object error) {
  if (error is TimeoutException) {
    return 'timed out (firewall drop, or this machine is on a different network)';
  }
  if (error is SocketException) {
    final osError = error.osError;
    if (osError != null) {
      return 'errno ${osError.errorCode} (${osError.message})';
    }
    return 'unreachable';
  }
  return error.toString();
}

class AdbDevice {
  const AdbDevice({
    required this.serial,
    required this.status,
    required this.description,
  });

  final String serial;
  final String status;
  final String description;
}

List<AdbDevice> parseAdbDevices(String output) {
  final devices = <AdbDevice>[];
  final lines = const LineSplitter().convert(output);
  final headerIndex = lines.indexWhere(
    (line) => line.contains('List of devices attached'),
  );
  if (headerIndex == -1) {
    throw const FormatException('ADB returned an unrecognized device list.');
  }

  for (final line in lines.skip(headerIndex + 1)) {
    final trimmed = line.trim();
    if (trimmed.isEmpty || trimmed.startsWith('*')) {
      continue;
    }

    final fields = trimmed.split(RegExp(r'\s+'));
    if (fields.length < 2) {
      continue;
    }

    final serial = fields.first;
    final status = fields[1];
    String? modelField;
    for (final field in fields) {
      if (field.startsWith('model:')) {
        modelField = field;
        break;
      }
    }
    final model = modelField?.substring('model:'.length).replaceAll('_', ' ');
    devices.add(
      AdbDevice(
        serial: serial,
        status: status,
        description: model == null || model.isEmpty ? serial : model,
      ),
    );
  }
  return devices;
}

Future<String> _resolveAdbExecutable() async {
  final executableName = Platform.isWindows ? 'adb.exe' : 'adb';
  final environment = Platform.environment;
  final sdkRoots = <String?>[
    environment['ANDROID_SDK_ROOT'],
    environment['ANDROID_HOME'],
    if (Platform.isWindows && environment['LOCALAPPDATA'] != null)
      '${environment['LOCALAPPDATA']}${Platform.pathSeparator}Android${Platform.pathSeparator}Sdk',
    if (!Platform.isWindows && environment['HOME'] != null)
      '${environment['HOME']}${Platform.pathSeparator}Android${Platform.pathSeparator}Sdk',
  ];
  String? adbPath;
  for (final sdkRoot in sdkRoots) {
    if (sdkRoot == null || sdkRoot.isEmpty) continue;
    final candidate =
        '$sdkRoot${Platform.pathSeparator}platform-tools${Platform.pathSeparator}$executableName';
    if (await File(candidate).exists()) {
      adbPath = candidate;
      break;
    }
  }

  return adbPath ?? 'adb';
}

/// Lists Windows Bluetooth devices that are already paired. This uses the
/// registry-backed Plug and Play inventory, so no RFCOMM connection is needed
/// and a device can appear while its current profile connections are idle.
Future<List<DiscoveredNode>> findWindowsBluetoothPeers() async {
  if (!Platform.isWindows) {
    return const [];
  }
  const script = r'''
  $devices = Get-PnpDevice -Class Bluetooth -PresentOnly -ErrorAction SilentlyContinue |
    Where-Object { $_.InstanceId -match 'DEV_([0-9A-Fa-f]{12})' } |
    ForEach-Object {
      $raw = $Matches[1]
      [pscustomobject]@{
        name = $_.FriendlyName
        address = (($raw -split '(.{2})' | Where-Object { $_ }) -join ':').ToUpperInvariant()
      }
    } |
    Sort-Object address -Unique
  $devices | ConvertTo-Json -Compress
  ''';
  final result = await Process.run('powershell.exe', [
    '-NoProfile',
    '-NonInteractive',
    '-Command',
    script,
  ]);
  if (result.exitCode != 0) {
    throw ProcessException(
      'powershell.exe',
      const [
        '-NoProfile',
        '-NonInteractive',
        '-Command',
        'Bluetooth discovery',
      ],
      result.stderr.toString().trim(),
      result.exitCode,
    );
  }
  final output = result.stdout.toString().trim();
  if (output.isEmpty || output == 'null') {
    return const [];
  }
  final decoded = jsonDecode(output);
  final entries = decoded is List ? decoded : <dynamic>[decoded];
  return entries
      .whereType<Map>()
      .map((entry) {
        final name = entry['name']?.toString().trim();
        final address = entry['address']?.toString().trim();
        if (address == null || address.isEmpty) {
          return null;
        }
        return DiscoveredNode(
          id: 'BT ${name == null || name.isEmpty ? address : name}',
          address: address,
          transport: 'Bluetooth (RFCOMM)',
          port: 0,
          allAddresses: const [],
        );
      })
      .whereType<DiscoveredNode>()
      .toList();
}

Future<List<AdbDevice>> findAdbDevices() async {
  if (!Platform.isWindows && !Platform.isLinux && !Platform.isMacOS) {
    throw UnsupportedError(
      'ADB USB discovery is supported on desktop hosts only.',
    );
  }
  final executable = await _resolveAdbExecutable();
  ProcessResult result;
  try {
    result = await Process.run(executable, const ['devices', '-l']);
  } on ProcessException catch (error) {
    throw StateError(
      'ADB was not found. Install Android SDK Platform-Tools or add adb to PATH. ${error.message}',
    );
  }
  if (result.exitCode != 0) {
    throw ProcessException(
      executable,
      const ['devices', '-l'],
      result.stderr.toString().trim(),
      result.exitCode,
    );
  }
  return parseAdbDevices(result.stdout.toString());
}

/// Asks an ADB-connected device for its Wi-Fi IPv4 address. The direct USB
/// transport is not implemented yet, but this seeds the peer picker with the
/// device's real LAN address so an ADB-discovered phone is still connectable
/// today over the Wi-Fi path without waiting for mDNS.
Future<String?> findAdbWlan4Address(String serial) async {
  final executable = await _resolveAdbExecutable();
  for (final interface in const ['wlan0', 'wlan1']) {
    ProcessResult result;
    try {
      result = await Process.run(executable, [
        '-s',
        serial,
        'shell',
        'ip',
        '-f',
        'inet',
        'addr',
        'show',
        interface,
      ]);
    } on ProcessException {
      return null;
    }
    if (result.exitCode != 0) {
      continue;
    }
    final match = RegExp(r'inet\s+(\d+\.\d+\.\d+\.\d+)/')
        .firstMatch(result.stdout.toString());
    final address = match?.group(1);
    if (address != null && address != '127.0.0.1') {
      return address;
    }
  }
  return null;
}

/// (Re)applies the TCP tunnel rules that carry MLRC ACCS traffic across the
/// USB cable for one ADB device. The device-side reverse-connect port is
/// distinct from the device's receive/listen port because `adb reverse`
/// occupies its local endpoint. The rules are idempotent; an empty list means
/// all rules were applied successfully.
Future<List<String>> setupAdbUsbTunnels(String serial) async {
  final executable = await _resolveAdbExecutable();
  final data = LocalPeerDiscovery.usbTunnelDataPort;
  final phoneConnect = LocalPeerDiscovery.usbTunnelPhoneConnectPort;
  final hostConnect = LocalPeerDiscovery.usbTunnelHostConnectPort;
  final presence = LocalPeerDiscovery.usbTunnelPresencePort;
  final realPresence = LocalPeerDiscovery.fixedPresencePort;
  final failures = <String>[];
  for (final direction in ['forward', 'reverse']) {
    try {
      final result = await Process.run(executable, [
        '-s',
        serial,
        direction,
        '--remove',
        'tcp:$data',
      ]);
      final message = result.stderr.toString().trim();
      if (result.exitCode != 0 &&
          !message.toLowerCase().contains('not found')) {
        failures.add(
          'adb $direction --remove tcp:$data: '
          '${message.isEmpty ? 'exit code ${result.exitCode}' : message}',
        );
      }
    } on ProcessException catch (error) {
      failures.add('adb $direction --remove tcp:$data: ${error.message}');
    }
  }
  final rules = <List<String>>[
    ['forward', 'tcp:$hostConnect', 'tcp:$data'],
    ['forward', 'tcp:$presence', 'tcp:$realPresence'],
    ['reverse', 'tcp:$phoneConnect', 'tcp:$data'],
    ['reverse', 'tcp:$presence', 'tcp:$realPresence'],
  ];
  for (final rule in rules) {
    try {
      final result = await Process.run(executable, ['-s', serial, ...rule]);
      if (result.exitCode != 0) {
        final message = result.stderr.toString().trim();
        failures.add(
          'adb ${rule.join(' ')}: '
          '${message.isEmpty ? 'exit code ${result.exitCode}' : message}',
        );
      }
    } on ProcessException catch (error) {
      failures.add('adb ${rule.join(' ')}: ${error.message}');
    }
  }
  return failures;
}

class LocalPeerDiscovery {
  LocalPeerDiscovery({
    required this.onNodesChanged,
    required this.onError,
    this.onControlRequest,
  });

  static const _serviceType = '_mlrc-accs._tcp';

  /// Fixed presence port shared by the TCP discovery responder and the Rust
  /// UDP transport (which binds this same number). Fixed so firewall rules,
  /// packet captures, and manual testing stay predictable across both nodes.
  static const int fixedPresencePort = 38421;

  /// Ports for the interim direct USB link. Screen-share frames travel
  /// through an `adb forward`/`adb reverse` tunnel on [usbTunnelDataPort];
  /// presence handshakes run against [usbTunnelPresencePort], which the
  /// tunnel maps to [fixedPresencePort] at the far end of the cable.
  static const int usbTunnelDataPort = 38430;
  static const int usbTunnelPhoneConnectPort = 38432;
  static const int usbTunnelHostConnectPort = 38433;
  static const int usbTunnelPresencePort = 38431;

  /// Fixed first-contact payload the presence TCP listener writes and closes.
  /// Probers must see exactly this before trusting a peer: `adb reverse`
  /// sockets on the phone are accepted locally by adbd even when the cable
  /// path beyond them is dead, so connect() alone would be a phantom.
  static const String presenceGreeting = 'MLRC-ACCS';

  /// Node id used for the loopback USB peer on Android (probe-managed and
  /// manual button addions share it).
  static const String usbTunnelNodeId = 'USB Host (ADB tunnel)';

  static const Duration _usbProbeInterval = Duration(seconds: 3);
  static const Duration _usbProbeTimeout = Duration(seconds: 1);
  static const int _usbProbeFailuresBeforeRemoval = 2;

  Timer? _usbProbeTimer;
  bool _usbProbeInFlight = false;
  int _usbProbeConsecutiveFailures = 0;

  final void Function(List<DiscoveredNode> nodes) onNodesChanged;
  final void Function(Object error) onError;
  final Future<Map<String, dynamic>> Function(Map<String, dynamic> request)?
  onControlRequest;
  final Map<String, DiscoveredNode> _nodes = {};
  PeerIdentity? _identity;
  final Set<String> _localIpv4Addresses = {};

  String? _serviceName;
  ServerSocket? _server;
  BonsoirBroadcast? _broadcast;
  BonsoirDiscovery? _discovery;
  StreamSubscription<dynamic>? _discoverySubscription;
  bool _broadcastStarted = false;
  bool _discoveryStarted = false;
  final String _instanceId = '$pid-${DateTime.now().microsecondsSinceEpoch}';

  int get port {
    final server = _server;
    if (server == null) {
      throw StateError('Peer discovery has not started.');
    }
    return server.port;
  }

  /// Adds a manually typed peer so a session can be established without
  /// depending on mDNS discovery working on the local network.
  DiscoveredNode addManualNode(String rawAddress, {int? port}) {
    final parsed = InternetAddress.tryParse(rawAddress.trim());
    if (parsed == null || parsed.type != InternetAddressType.IPv4) {
      throw FormatException(
        'Enter the peer\u2019s IPv4 address, for example 192.168.1.140.',
        rawAddress,
      );
    }
    final resolvedPort = port ?? fixedPresencePort;
    if (resolvedPort < 1 || resolvedPort > 65535) {
      throw RangeError.range(resolvedPort, 1, 65535, 'port');
    }
    final node = DiscoveredNode(
      id: 'Manual ${parsed.address}',
      address: parsed.address,
      transport: 'Manual (Wi-Fi)',
      port: resolvedPort,
      allAddresses: [parsed.address],
    );
    _nodes[node.id] = node;
    onNodesChanged(_nodes.values.toList());
    return node;
  }

  /// Adds the loopback peer used by the direct USB link on the Android side.
  /// It stands in for the desktop host: while the phone is attached, the
  /// host's peer discovery applies `adb reverse`, so 127.0.0.1 on the phone
  /// reaches the host machine through the cable. While discovery runs this
  /// node is also (and normally only) managed by the loopback probe below;
  /// the button uses this as a manual retry.
  DiscoveredNode addUsbTunnelNode() {
    final node = DiscoveredNode(
      id: usbTunnelNodeId,
      address: '127.0.0.1',
      transport: 'USB (ADB tunnel)',
      port: usbTunnelPresencePort,
      allAddresses: const ['127.0.0.1'],
    );
    _nodes[node.id] = node;
    // Give a manual add a full debounce window before the probe may take it
    // back out (the desktop app may be starting up right now).
    _usbProbeConsecutiveFailures = 0;
    onNodesChanged(_nodes.values.toList());
    return node;
  }

  /// Arms the Android-only loopback probe that keeps the USB (ADB tunnel)
  /// peer present exactly while the desktop host is reachable through the
  /// cable. 127.0.0.1:[usbTunnelPresencePort] is the device end of the
  /// host's `adb reverse` rules: a full [presenceGreeting] round trip proves
  /// the rules are live *and* the desktop's presence listener answers —
  /// adbd accepts these loopback sockets even over a dead tunnel, so a bare
  /// connect() would be a phantom candidate.
  void _startUsbTunnelProbe() {
    if (!Platform.isAndroid || _usbProbeTimer != null) {
      return;
    }
    _usbProbeConsecutiveFailures = 0;
    _usbProbeTimer = Timer.periodic(_usbProbeInterval, (_) {
      unawaited(_probeUsbTunnel());
    });
    unawaited(_probeUsbTunnel());
  }

  Future<void> _probeUsbTunnel() async {
    if (_usbProbeInFlight) {
      return;
    }
    _usbProbeInFlight = true;
    PeerIdentityAnnouncement? identity;
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        usbTunnelPresencePort,
        timeout: _usbProbeTimeout,
      );
      try {
        socket.setOption(SocketOption.tcpNoDelay, true);
      } catch (_) {
        // Best effort; the greeting check does not depend on it.
      }
      try {
        final chunk = await socket.first.timeout(_usbProbeTimeout);
        identity = PeerIdentityAnnouncement.parse(
          utf8.decode(chunk, allowMalformed: true).trim(),
        );
      } finally {
        socket.destroy();
      }
    } on SocketException {
      identity = null;
    } on TimeoutException {
      // No greeting back: the reverse rule exists but the far end (cable,
      // adb server, or desktop app) is not carrying the path right now.
      identity = null;
    } catch (_) {
      // Anything else — e.g. the loopback socket accepted but closed
      // without a single byte (StateError on the first chunk) — counts as
      // "not reachable": for a liveness probe, failing closed is always
      // safe, and a missing USB candidate only withholds a switch target.
      identity = null;
    } finally {
      _usbProbeInFlight = false;
    }
    _applyUsbProbeResult(identity);
  }

  void _applyUsbProbeResult(PeerIdentityAnnouncement? identity) {
    if (identity != null) {
      _usbProbeConsecutiveFailures = 0;
      final existing = _nodes[usbTunnelNodeId];
      if (existing == null ||
          existing.nodeId != identity.nodeId ||
          existing.displayName != identity.displayName) {
        _nodes[usbTunnelNodeId] = DiscoveredNode(
          id: usbTunnelNodeId,
          address: '127.0.0.1',
          transport: 'USB (ADB tunnel)',
          port: usbTunnelPresencePort,
          allAddresses: const ['127.0.0.1'],
          nodeId: identity.nodeId,
          displayName: identity.displayName,
        );
        _publishNodes();
      }
      return;
    }
    if (!_nodes.containsKey(usbTunnelNodeId)) {
      return;
    }
    _usbProbeConsecutiveFailures += 1;
    // Debounce: a single blip (adbd restart, radio hiccup) must not pull the
    // USB candidate out from under the policy engine mid-session; two
    // consecutive failed probes (~6 s) mean the cable or the desktop app
    // genuinely went away.
    if (_usbProbeConsecutiveFailures >= _usbProbeFailuresBeforeRemoval) {
      _nodes.remove(usbTunnelNodeId);
      _publishNodes();
    }
  }

  Future<void> start() async {
    try {
      await stop();
    } catch (error) {
      // A broken previous session must never block a fresh start: stop()
      // already released every resource it owns, so reporting is enough.
      onError(error);
    }
    _nodes.clear();
    _identity = await PeerIdentity.loadOrCreate();
    _serviceName = 'MLRC ACCS @ ${_identity!.displayName}';
    _localIpv4Addresses.clear();
    for (final interface in await NetworkInterface.list(
      type: InternetAddressType.IPv4,
      includeLoopback: false,
      includeLinkLocal: true,
    )) {
      for (final address in interface.addresses) {
        _localIpv4Addresses.add(address.address);
      }
    }

    try {
      try {
        _server = await ServerSocket.bind(
          InternetAddress.anyIPv4,
          fixedPresencePort,
        );
      } on SocketException catch (error) {
        throw StateError(
          'Presence port $fixedPresencePort is unavailable '
          '(${error.osError?.message ?? error.message}). '
          'Another MLRC ACCS instance may already be running on this machine.',
        );
      }
      _server!.listen(_servePresenceConnection, onError: onError);

      final service = BonsoirService(
        name: _serviceName!,
        type: _serviceType,
        port: _server!.port,
        attributes: {
          'id': _instanceId,
          'v': '2',
          'node_id': _identity!.nodeId,
          'display_name': _identity!.displayName,
        },
      );
      _broadcast = BonsoirBroadcast(service: service);
      await _broadcast!.initialize();
      await _broadcast!.start();
      _broadcastStarted = true;

      _discovery = BonsoirDiscovery(type: _serviceType);
      await _discovery!.initialize();
      final events = _discovery!.eventStream;
      if (events == null) {
        throw StateError(
          'The local discovery event stream was not initialized.',
        );
      }

      _discoverySubscription = events.listen(
        _handleDiscoveryEvent,
        onError: onError,
      );
      await _discovery!.start();
      _discoveryStarted = true;
      _publishNodes();
      _startUsbTunnelProbe();
    } catch (_) {
      try {
        await stop();
      } catch (_) {
        // stop() reports its own teardown problems step by step; a partial
        // teardown must not mask the original start() failure.
      }
      rethrow;
    }
  }

  Future<void> _servePresenceConnection(Socket socket) async {
    try {
      socket.writeln(
        PeerIdentityAnnouncement(
          nodeId: _identity!.nodeId,
          displayName: _identity!.displayName,
        ).encode(),
      );
      await socket.flush();
      if (onControlRequest == null) return;
      final input = StreamIterator<String>(
        utf8.decoder.bind(socket).transform(const LineSplitter()),
      );
      if (await input.moveNext().timeout(const Duration(milliseconds: 750))) {
        final request = jsonDecode(input.current);
        if (request is Map && request['magic'] == 'MLRC-CTRL/2') {
          final response = await onControlRequest!(
            Map<String, dynamic>.from(request),
          ).timeout(const Duration(seconds: 8));
          socket.writeln(jsonEncode({'magic': 'MLRC-CTRL-ACK/2', ...response}));
          await socket.flush();
        }
      }
    } on TimeoutException {
      // Plain presence probes only consume the identity line.
    } on FormatException {
      // Ignore unrelated clients.
    } catch (error) {
      onError(error);
    } finally {
      await socket.close();
    }
  }

  /// Tears the session down step by step so one faulty Bonsoir step can
  /// never leave the presence socket bound or the UI half-stopped: each
  /// step always runs, references are dropped before awaiting, every Bonsoir
  /// call is time-boxed so a hung stop cannot freeze the discovery toggle,
  /// and failures are collected and re-thrown together at the end.
  Future<void> stop() async {
    final failures = <String>[];

    // The probe is torn down first and unconditionally: it holds only a
    // timer, and a probe firing mid-teardown would resurrect the USB peer
    // after stop() has cleared the node list.
    final probe = _usbProbeTimer;
    _usbProbeTimer = null;
    if (probe != null) {
      probe.cancel();
    }
    _usbProbeConsecutiveFailures = 0;

    final subscription = _discoverySubscription;
    _discoverySubscription = null;
    if (subscription != null) {
      try {
        await subscription.cancel().timeout(const Duration(seconds: 2));
      } catch (error) {
        failures.add('discovery events: $error');
      }
    }

    final discovery = _discovery;
    _discovery = null;
    if (discovery != null && _discoveryStarted) {
      _discoveryStarted = false;
      try {
        await discovery.stop().timeout(const Duration(seconds: 2));
      } catch (error) {
        failures.add('discovery browser: $error');
      }
    }

    final broadcast = _broadcast;
    _broadcast = null;
    if (broadcast != null && _broadcastStarted) {
      _broadcastStarted = false;
      try {
        await broadcast.stop().timeout(const Duration(seconds: 2));
      } catch (error) {
        failures.add('presence broadcast: $error');
      }
    }

    // The presence socket is closed last and unconditionally: even when a
    // Bonsoir step above failed, port 38421 must be released so the next
    // start (or the Rust UDP transport) can bind it again.
    final server = _server;
    _server = null;
    if (server != null) {
      try {
        await server.close();
      } catch (error) {
        failures.add('presence socket: $error');
      }
    }

    if (failures.isNotEmpty) {
      throw StateError(
        'Discovery teardown reported problems: ${failures.join('; ')}',
      );
    }
  }

  void _handleDiscoveryEvent(dynamic event) {
    if (event is BonsoirDiscoveryServiceFoundEvent) {
      final service = event.service;
      if (service.attributes['id'] != _instanceId) {
        unawaited(_resolveService(service));
      }
      return;
    }

    if (event is BonsoirDiscoveryServiceResolvedEvent) {
      final service = event.service;
      if (service.attributes['id'] == _instanceId) {
        return;
      }
      final addresses = service.hostAddresses;
      final routable = <String>[];
      final linkLocal = <String>[];
      for (final address in addresses) {
        final parsedAddress = InternetAddress.tryParse(address);
        if (parsedAddress?.type != InternetAddressType.IPv4) {
          continue;
        }
        final value = parsedAddress!.address;
        if (isLocalPeerAddress(value, _localIpv4Addresses)) {
          continue;
        }
        if (value.startsWith('169.254.') || value == '127.0.0.1') {
          linkLocal.add(value);
        } else {
          routable.add(value);
        }
      }
      if (routable.isEmpty && linkLocal.isEmpty) {
        _nodes.remove(service.name);
        _publishNodes();
        return;
      }
      String? ipv4Address;
      for (final candidate in routable) {
        if (ipv4Address == null ||
            _ipv4Preference(candidate) < _ipv4Preference(ipv4Address)) {
          ipv4Address = candidate;
        }
      }
      ipv4Address ??= linkLocal.isEmpty ? null : linkLocal.first;
      _nodes[service.name] = DiscoveredNode(
        id: service.name,
        address: ipv4Address ?? 'IPv4 address unavailable',
        transport: 'Wi-Fi (mDNS)',
        port: service.port,
        allAddresses: [...routable, ...linkLocal],
        nodeId: service.attributes['node_id'],
        displayName: service.attributes['display_name'] ?? service.name,
      );
      _publishNodes();
      return;
    }

    if (event is BonsoirDiscoveryServiceLostEvent) {
      final service = event.service;
      final existing = _nodes[service.name];
      if (existing != null && existing.nodeId != null) {
        _nodes[service.name] = DiscoveredNode(
          id: existing.id,
          address: existing.address,
          transport: existing.transport,
          port: existing.port,
          status: 'unavailable',
          allAddresses: existing.allAddresses,
          nodeId: existing.nodeId,
          displayName: existing.displayName,
        );
        _publishNodes();
      } else if (_nodes.remove(service.name) != null) {
        _publishNodes();
      }
    }
  }

  void _publishNodes() {
    onNodesChanged(List.unmodifiable(_nodes.values.toList()));
  }

  Future<void> _resolveService(BonsoirService service) async {
    try {
      await service.resolve(_discovery!.serviceResolver);
    } catch (error) {
      onError(error);
    }
  }
}
