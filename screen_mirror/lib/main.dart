import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'app_log.dart';
import 'debug_services.dart';
import 'screen_capture_service.dart';
import 'rust_transport.dart';

void main() {
  AppLog.init();
  runApp(const WatcherTerminalApp());
}

class WatcherTerminalApp extends StatelessWidget {
  const WatcherTerminalApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Watcher Terminal',
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF0F172A),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFF38BDF8),
          surface: Color(0xFF1E293B),
        ),
      ),
      home: const TerminalDashboard(),
    );
  }
}

class TerminalDashboard extends StatefulWidget {
  const TerminalDashboard({super.key});

  @override
  State<TerminalDashboard> createState() => _TerminalDashboardState();
}

class _TerminalDashboardState extends State<TerminalDashboard> {
  // Compile-time environment flags loaded via --dart-define-from-file
  static const String _envMode = String.fromEnvironment(
    'OPERATION_MODE',
    defaultValue: 'Standby',
  );
  static const bool _envDebugLogs = bool.fromEnvironment(
    'ENABLE_DEBUG_LOGS',
    defaultValue: false,
  );
  static const bool _showDebugPanel = bool.fromEnvironment(
    'SHOW_DEBUG_PANEL',
    defaultValue: false,
  );

  final List<String> _logs = [];
  final ScrollController _scrollController = ScrollController();

  bool _isStreaming = false;
  late String _activeMode;
  bool _initialized = false;
  final ScreenCaptureService _screenCaptureService = ScreenCaptureService();
  late final LocalPeerDiscovery _peerDiscovery;
  RustTransport? _rustTransport;
  Timer? _receivePollTimer;
  Timer? _streamTimer;
  bool _queueFullLogged = false;
  bool _captureErrorLogged = false;
  String _transportLabel = 'Rust UDP';
  bool _isCapturing = false;
  bool _isDiscovering = false;
  bool _isStopping = false;
  int _lastLoggedSentBytes = 0;
  DateTime? _receiveStartedAt;
  bool _loggedReceiveTimeout = false;
  int _receivedFrameCount = 0;
  String? _lastReceivedFrameAt;
  Uint8List? _screenshot;
  List<DiscoveredNode> _networkNodes = [];
  List<AdbDevice> _adbDevices = [];
  List<DiscoveredNode> _adbNodes = [];
  final TextEditingController _manualAddressController =
      TextEditingController();
  int _screencapCount = 0;
  String _lastScreencapTime = 'Never';
  String? _selectedPeerId;

  // --- H.264 video + fallback-policy state ---------------------------------
  // Decoded receive-side video frame (RGBA), kept across transport restarts.
  ui.Image? _videoFrame;
  // Transmit-side video pipeline flags.
  bool _videoTxActive = false;
  bool _stillImageMode = false;
  // Wire comm kind of the live session: 0 Wi-Fi, 1 USB, 2 Bluetooth
  // (same mapping the Rust policy ABI uses).
  int? _sessionComm;
  String? _sessionPeerId;
  Timer? _policyTimer;
  bool _policyBusy = false;
  // Per-link metrics survive handovers so candidates reach "measured" status.
  final Map<int, LinkMetricsSnapshot> _linkMetricsByComm = {};
  String _appliedProfileKey = '';
  // Manually added bonded-Bluetooth peers (Android lists bonded devices;
  // Windows relies on the MAC typed into the manual peer box).
  List<DiscoveredNode> _btNodes = [];
  DateTime _lastFrameLogAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _videoDecodeErrorLogged = false;

  static const String _btTransportName = 'Bluetooth (RFCOMM)';

  /// Abstract LocalServerSocket name shared with the Kotlin BluetoothRelay
  /// (packages/flutter_screen_recording). On Android the Rust backend dials
  /// this relay instead of a BD_ADDR, because Kotlin owns the RFCOMM socket.
  static const String _btRelaySocketName = 'mlrc_bt_relay';
  static const String _usbTransportName = 'USB (ADB tunnel)';
  static const MethodChannel _bluetoothChannel = MethodChannel(
    'mlrc_bluetooth',
  );
  static final RegExp _macPattern = RegExp(
    r'^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$',
  );

  String get _commType {
    final comm = _sessionComm;
    if (_isStreaming && comm != null) {
      if (comm == mlrcCommUsb) return 'USB (ADB tunnel)';
      if (comm == mlrcCommBluetooth) return 'Bluetooth (RFCOMM)';
      return 'Wi-Fi (Rust UDP)';
    }
    for (final node in _peerPickerItems()) {
      if (node.id == _selectedPeerId) {
        if (node.transport == _usbTransportName) return 'USB (ADB tunnel)';
        if (node.transport == _btTransportName) return 'Bluetooth (RFCOMM)';
        return 'Wi-Fi (Rust UDP)';
      }
    }
    return 'Not selected';
  }

  IconData get _commIcon {
    final comm = _sessionComm;
    final selected = _peerPickerItems().where(
      (node) => node.id == _selectedPeerId,
    );
    final selectedTransport = selected.isEmpty
        ? null
        : selected.first.transport;
    if (comm == mlrcCommUsb || selectedTransport == _usbTransportName) {
      return Icons.usb;
    }
    if (comm == mlrcCommBluetooth || selectedTransport == _btTransportName) {
      return Icons.bluetooth;
    }
    return Icons.wifi;
  }

  @override
  void initState() {
    super.initState();
    _activeMode = _envMode;
    _peerDiscovery = LocalPeerDiscovery(
      onNodesChanged: (nodes) {
        if (!mounted) {
          return;
        }
        final knownIds = _networkNodes.map((node) => node.id).toSet();
        for (final node in nodes) {
          if (!knownIds.contains(node.id)) {
            _logEvent(
              '[Discovery] Peer "${node.id}" reachable at '
              '${node.address}:${node.port}'
              '${node.allAddresses.length > 1 ? ' (all IPv4: ${node.allAddresses.join(', ')})' : ''}.',
            );
          }
        }
        setState(() {
          _networkNodes = nodes;
          final selectedStillKnown =
              _selectedPeerId != null &&
              (nodes.any((node) => node.id == _selectedPeerId) ||
                  _adbNodes.any((node) => node.id == _selectedPeerId) ||
                  _btNodes.any((node) => node.id == _selectedPeerId));
          if (!selectedStillKnown) {
            _selectedPeerId = null;
          }
        });
      },
      onError: (error) {
        if (mounted) _logEvent('[Discovery error] $error');
      },
    );
    if (_showDebugPanel) {
      developer.registerExtension('ext.mlrc.e2e', (method, parameters) async {
        final action = parameters['action'] ?? '';
        try {
          switch (action) {
            case 'discover':
              if (!_isDiscovering) await _toggleDeviceDiscovery();
              return developer.ServiceExtensionResponse.result(
                jsonEncode({'ok': true}),
              );
            case 'start':
              final transport = parameters['transport'];
              final mode = parameters['mode'];
              final payload = parameters['payload'];
              final peerAddress = parameters['peerAddress'];
              if (transport == null || mode == null) {
                throw const FormatException('transport and mode are required');
              }
              final items = _peerPickerItems();
              final matches = items.where((node) {
                if (transport == 'wifi') {
                  return !_nodeMatchesComm(node, mlrcCommUsb) &&
                      !_nodeMatchesComm(node, mlrcCommBluetooth);
                }
                if (transport == 'usb') {
                  return _nodeMatchesComm(node, mlrcCommUsb);
                }
                if (transport == 'bluetooth') {
                  return _nodeMatchesComm(node, mlrcCommBluetooth) &&
                      (node.id.contains('moto g54') ||
                          node.id.contains('MOBILE-OCCLIA'));
                }
                return false;
              }).toList();
              if (matches.isEmpty &&
                  transport == 'wifi' &&
                  peerAddress != null) {
                matches.add(_peerDiscovery.addManualNode(peerAddress));
              }
              if (matches.isEmpty) {
                throw StateError('No $transport peer discovered');
              }
              final peer = matches.first;
              setState(() => _selectedPeerId = peer.id);
              await _startSession(
                mode,
                peer,
                e2ePayload: payload == null
                    ? null
                    : Uint8List.fromList(utf8.encode(payload)),
              );
              return developer.ServiceExtensionResponse.result(
                jsonEncode({
                  'ok': true,
                  'streaming': _isStreaming,
                  'comm': _sessionComm,
                  'peer': peer.id,
                }),
              );
            case 'stop':
              await _stopWatcher();
              return developer.ServiceExtensionResponse.result(
                jsonEncode({'ok': true}),
              );
            case 'inject':
              final transport = _rustTransport;
              final payload = parameters['payload'];
              if (transport == null || !_isStreaming || payload == null) {
                throw StateError('No active session or payload');
              }
              transport.sendFrame(Uint8List.fromList(utf8.encode(payload)));
              return developer.ServiceExtensionResponse.result(
                jsonEncode({'ok': true}),
              );
            case 'state':
              final interfaces = await NetworkInterface.list(
                type: InternetAddressType.IPv4,
                includeLoopback: false,
                includeLinkLocal: false,
              );
              return developer.ServiceExtensionResponse.result(
                jsonEncode({
                  'streaming': _isStreaming,
                  'discovering': _isDiscovering,
                  'mode': _activeMode,
                  'comm': _sessionComm,
                  'peer': _sessionPeerId,
                  'receivedFrameCount': _receivedFrameCount,
                  'lastReceivedFrameAt': _lastReceivedFrameAt,
                  'localAddresses': interfaces
                      .expand((interface) => interface.addresses)
                      .map((address) => address.address)
                      .toList(),
                  'peers': _peerPickerItems()
                      .map(
                        (node) => {
                          'id': node.id,
                          'address': node.address,
                          'transport': node.transport,
                        },
                      )
                      .toList(),
                  'logs': _logs
                      .sublist(_logs.length > 20 ? _logs.length - 20 : 0)
                      .toList(),
                }),
              );
            default:
              return developer.ServiceExtensionResponse.error(
                developer.ServiceExtensionResponse.invalidParams,
                'Unknown action: $action',
              );
          }
        } catch (error) {
          return developer.ServiceExtensionResponse.error(
            developer.ServiceExtensionResponse.extensionError,
            error.toString(),
          );
        }
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initialized) {
      _initialized = true;
      _logEvent('System initialized. OS: ${Theme.of(context).platform.name}');
      if (_envDebugLogs) {
        _logEvent('[DEBUG] Debug logging is active.');
      }
      if (_showDebugPanel) {
        _logEvent('[DEBUG] Debug panel enabled via config profile.');
        _logEvent(
          '[DEBUG] Screen capture and peer discovery require explicit user action.',
        );
      }
      try {
        RustTransport.verifyAvailable();
        _logEvent(
          '[Transport] Native backend loaded successfully for '
          '${Theme.of(context).platform.name}.',
        );
      } catch (error) {
        _logEvent(
          '[Transport error] Native backend cannot be loaded: $error '
          'Rebuild the platform package before starting a session.',
        );
      }
    }
  }

  @override
  void dispose() {
    unawaited(_stopWatcher());
    unawaited(
      _peerDiscovery.stop().catchError((Object error) {
        AppLog.line('[Discovery] shutdown stop problem: $error');
      }),
    );
    _videoFrame?.dispose();
    _videoFrame = null;
    _manualAddressController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _captureScreen({bool periodic = false}) async {
    setState(() => _isCapturing = true);
    if (!periodic) {
      _logEvent('[Capture] Capturing the next screen frame.');
    }
    try {
      final image = await _screenCaptureService.captureCurrentScreen();
      if (!mounted) {
        return;
      }
      setState(() {
        _screenshot = image;
        _screencapCount++;
        _lastScreencapTime = DateTime.now().toLocal().toString().substring(
          11,
          19,
        );
      });
      if (!periodic || _screencapCount % 20 == 1) {
        _logEvent(
          '[Capture] Screen captured in memory (#$_screencapCount, ${image.length} bytes); temporary capture data was removed.',
        );
      }
      if (_isStreaming && _activeMode == 'Transmit') {
        try {
          final transport = _rustTransport!;
          if (_videoTxActive && !_stillImageMode) {
            final encoded = await transport.encodeVideoFrameAsync(image);
            if (encoded != null) {
              // Rate control may skip a frame; only real encodings are sent.
              transport.sendFrame(encoded);
            }
          } else {
            transport.sendFrame(image);
          }
          _queueFullLogged = false;
          _captureErrorLogged = false;
          if (!periodic || _screencapCount % 20 == 1) {
            _logEvent(
              '[Network] Queued $_screencapCount frame over $_transportLabel.',
            );
          }
        } catch (error) {
          if (_videoTxActive) {
            _videoTxActive = false;
            _logEvent(
              '[Video] H.264 encode/send failed: $error Falling back to '
              'JPEG still frames for this session.',
            );
            try {
              _rustTransport?.sendFrame(image);
            } catch (_) {
              // The queue-full warning below covers a repeated failure.
            }
          }
          if (!_queueFullLogged) {
            _queueFullLogged = true;
            _logEvent(
              '[Network warning] Dropping frames: $error Captures keep '
              'running; queueing resumes automatically once the peer drains.',
            );
          }
        }
      }
    } catch (error) {
      if (mounted && !_captureErrorLogged) {
        _captureErrorLogged = true;
        _logEvent(
          '[Capture error] $error If capture keeps failing, further errors '
          'this session are counted quietly; the streaming session stays '
          'up but sends nothing until capture recovers.',
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isCapturing = false);
      }
    }
  }

  Future<void> _toggleDeviceDiscovery() async {
    if (_isDiscovering) {
      String? stopFailure;
      try {
        await _peerDiscovery.stop();
      } catch (error) {
        stopFailure = '$error';
      }
      if (!mounted) return;
      // The toggle must flip to "not discovering" even when teardown
      // reported problems: stop() always releases the resources it owns,
      // and a stuck-on toggle would block starting discovery again.
      setState(() {
        _isDiscovering = false;
        _networkNodes = [];
        _btNodes = [];
      });
      if (stopFailure == null) {
        _logEvent('[Discovery] Local peer discovery stopped.');
      } else {
        _logEvent(
          '[Discovery warning] Local peer discovery stopped with cleanup '
          'problems: $stopFailure',
        );
      }
      return;
    }

    setState(() => _isDiscovering = true);
    _logEvent(
      '[Discovery] Starting opted-in MLRC peer discovery on the local network.',
    );
    try {
      await _peerDiscovery.start();
      if (mounted) {
        _logEvent('[Discovery] Local service discovery is active.');
      }
    } catch (error) {
      if (mounted) {
        setState(() => _isDiscovering = false);
        _logEvent('[Discovery error] $error');
      }
    }

    if (!mounted) return;
    if (Theme.of(context).platform == TargetPlatform.android) {
      await _seedBluetoothPeers();
      if (!mounted) return;
      _logEvent(
        '[USB] This app is running on the phone. For a direct USB session, '
        'keep the phone attached over ADB and run MLRC ACCS on the desktop '
        'with peer discovery on: the tunnel is probed through the cable '
        'every few seconds, so the desktop appears as '
        '"USB Host (ADB tunnel)" by itself. The "USB host (ADB tunnel)" '
        'button is only a manual retry.',
      );
      return;
    }

    try {
      final devices = await findAdbDevices();
      if (!mounted) return;
      setState(() => _adbDevices = devices);
      _logEvent('[USB] ADB reported ${devices.length} connected device(s).');
      final seeded = <DiscoveredNode>[];
      for (final device in devices) {
        if (device.status != 'device') {
          continue;
        }
        final failures = await setupAdbUsbTunnels(device.serial);
        if (failures.isEmpty) {
          seeded.add(
            DiscoveredNode(
              id: 'USB ${device.description}',
              address: '127.0.0.1',
              transport: 'USB (ADB tunnel)',
              port: LocalPeerDiscovery.usbTunnelPresencePort,
              allAddresses: const ['127.0.0.1'],
            ),
          );
          _logEvent(
            '[USB] Tunnelled "${device.description}" across the cable: '
            'frames travel through 127.0.0.1:${LocalPeerDiscovery.usbTunnelDataPort} '
            'and presence through 127.0.0.1:${LocalPeerDiscovery.usbTunnelPresencePort} '
            '(adb forward/reverse applied). Select it and press Start for '
            'a direct USB session.',
          );
        } else {
          _logEvent(
            '[USB] ADB tunnel setup failed for "${device.description}": '
            '${failures.join('; ')} The direct USB session will not work '
            'until the tunnel rules apply (is USB debugging authorized?).',
          );
        }
        final address = await findAdbWlan4Address(device.serial);
        if (address != null) {
          seeded.add(
            DiscoveredNode(
              id: 'ADB Wi-Fi ${device.description}',
              address: address,
              transport: 'ADB-seeded (Wi-Fi path)',
              port: LocalPeerDiscovery.fixedPresencePort,
              allAddresses: [address],
            ),
          );
        }
      }
      if (mounted) {
        setState(() => _adbNodes = seeded);
      }
    } catch (error) {
      if (mounted) {
        _logEvent('[USB discovery error] $error');
      }
    }
    await _seedBluetoothPeers();
  }

  Future<void> _seedBluetoothPeers() async {
    if (!Platform.isAndroid) {
      if (!Platform.isWindows) return;
      try {
        final seeded = await findWindowsBluetoothPeers();
        if (!mounted) return;
        setState(() => _btNodes = seeded);
        if (seeded.isEmpty) {
          _logEvent(
            '[Bluetooth] No paired Windows Bluetooth devices were found. '
            'Pair the phone once in Windows Settings; an active Bluetooth '
            'connection is not required for discovery.',
          );
        } else {
          _logEvent(
            '[Bluetooth] ${seeded.length} paired device(s) are available as '
            'RFCOMM peers: ${seeded.map((node) => node.id).join(', ')}.',
          );
        }
      } catch (error) {
        _logEvent(
          '[Bluetooth] Cannot enumerate paired Windows devices: $error',
        );
      }
      return;
    }
    try {
      var granted =
          await _bluetoothChannel.invokeMethod<bool>('btPermissionGranted') ??
          false;
      if (!granted) {
        granted =
            await _bluetoothChannel.invokeMethod<bool>(
              'requestBtPermissions',
            ) ??
            false;
      }
      if (!granted) {
        _logEvent(
          '[Bluetooth] Nearby/Bonded device access is not granted. Allow '
          'the Bluetooth permissions in the Android prompt or app settings.',
        );
        return;
      }
      final bonded =
          await _bluetoothChannel.invokeListMethod<Map>('listBonded') ??
          const <Map>[];
      final seeded = <DiscoveredNode>[];
      for (final entry in bonded) {
        final address = entry['address']?.toString();
        if (address == null || address.isEmpty) {
          continue;
        }
        final name = entry['name']?.toString() ?? address;
        seeded.add(
          DiscoveredNode(
            id: 'BT $name',
            address: address.toUpperCase(),
            transport: _btTransportName,
            port: 0,
            allAddresses: const [],
          ),
        );
      }
      if (!mounted) return;
      setState(() => _btNodes = seeded);
      if (seeded.isEmpty) {
        _logEvent(
          '[Bluetooth] No bonded Bluetooth devices on this phone. Pair the '
          'PC in Android Bluetooth settings, then toggle Peer Discovery '
          'again.',
        );
      } else {
        _logEvent(
          '[Bluetooth] ${seeded.length} bonded device(s) are available as '
          'RFCOMM peers: ${seeded.map((node) => node.id).join(', ')}.',
        );
      }
    } on MissingPluginException {
      _logEvent(
        '[Bluetooth] This build has no Bluetooth relay bridge; RFCOMM '
        'sessions are unavailable.',
      );
    } catch (error) {
      _logEvent('[Bluetooth] Cannot list bonded devices: $error');
    }
  }

  void _logEvent(String message) {
    AppLog.line(message);
    setState(() {
      final timestamp = DateTime.now()
          .toIso8601String()
          .split('T')
          .last
          .substring(0, 8);
      _logs.add('[$timestamp] $message');
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  /// mDNS, ADB-seeded, Bluetooth, and manually added peers share one picker.
  /// The same address can legitimately represent different transports (for
  /// example, both Wi-Fi discovery and ADB tunnel data use 127.0.0.1).
  List<DiscoveredNode> _peerPickerItems() {
    final seenPeers = <String>{};
    return [..._networkNodes, ..._adbNodes, ..._btNodes].where((node) {
      if (node.address == 'IPv4 address unavailable') {
        return true;
      }
      return seenPeers.add('${node.transport}|${node.address}');
    }).toList();
  }

  String _nodeLabel(DiscoveredNode node) {
    if (node.transport == _btTransportName) {
      return '${node.id} - Bluetooth - ${node.address}';
    }
    return '${node.id} - ${node.transport} - ${node.address}:${node.port}';
  }

  void _addManualPeer() {
    final raw = _manualAddressController.text.trim();
    if (raw.isEmpty) {
      _logEvent('[Manual] Type the peer\u2019s IPv4 address, then press Add.');
      return;
    }
    if (_macPattern.hasMatch(raw)) {
      // A colon/dash-separated MAC address is treated as a Bluetooth SPP
      // peer (Windows connects RFCOMM to it directly; on Android the Kotlin
      // relay dials the bonded device selected from listBonded instead).
      final mac = raw.toUpperCase().replaceAll('-', ':');
      final node = DiscoveredNode(
        id: 'BT $mac',
        address: mac,
        transport: _btTransportName,
        port: 0,
        allAddresses: const [],
      );
      setState(() {
        _btNodes = [
          ..._btNodes.where((existing) => existing.address != mac),
          node,
        ];
        _selectedPeerId = node.id;
      });
      _logEvent(
        '[Manual] Added Bluetooth peer "$mac". Pair the phone in Windows '
        'Bluetooth settings first, then select it and press Start.',
      );
      return;
    }
    try {
      final node = _peerDiscovery.addManualNode(raw);
      _manualAddressController.clear();
      setState(() => _selectedPeerId = node.id);
      _logEvent(
        '[Manual] Added "${node.id}" at ${node.address}:${node.port} and '
        'selected it. Press Start Transmitting or Start Receiving to '
        'connect now, without waiting for discovery.',
      );
    } catch (error) {
      _logEvent('[Manual error] $error');
    }
  }

  void _addUsbHostPeer() {
    try {
      final node = _peerDiscovery.addUsbTunnelNode();
      setState(() => _selectedPeerId = node.id);
      _logEvent(
        '[USB] Added "${node.id}" at 127.0.0.1:${node.port}. While peer '
        'discovery runs, the phone probes the adb-reverse tunnel through '
        'the cable every few seconds and keeps (or removes) this peer '
        'automatically; pressing the button just retries now. Press Start '
        'Transmitting or Start Receiving to connect.',
      );
    } catch (error) {
      _logEvent('[USB error] $error');
    }
  }

  Future<void> _toggleWatcher(String mode) async {
    if (_isStopping) return;
    if (_isStreaming && _activeMode == mode) {
      await _stopWatcher();
      return;
    }
    if (_isStreaming) {
      await _stopWatcher();
    }

    if (!_isDiscovering) {
      await _toggleDeviceDiscovery();
      if (_isDiscovering) {
        _logEvent(
          '[Network] Discovery started. Select the other device, then start again.',
        );
      }
      return;
    }

    DiscoveredNode? peer;
    for (final node in [..._networkNodes, ..._adbNodes, ..._btNodes]) {
      if (node.id == _selectedPeerId) {
        peer = node;
        break;
      }
    }
    if (peer == null) {
      _logEvent('[Network error] Select a discovered peer before connecting.');
      return;
    }
    await _startSession(mode, peer);
  }

  /// Opens one transport session in [mode] toward [peer]. Manual starts and
  /// automatic policy handovers share this path; the comm kind follows the
  /// peer's transport tag (Wi-Fi UDP, USB ADB tunnel, or Bluetooth RFCOMM).
  Future<void> _startSession(
    String mode,
    DiscoveredNode peer, {
    Uint8List? e2ePayload,
  }) async {
    final viaUsbTunnel = peer.transport == _usbTransportName;
    final viaBluetooth = peer.transport == _btTransportName;
    final int comm;
    if (viaBluetooth) {
      comm = mlrcCommBluetooth;
    } else if (viaUsbTunnel) {
      comm = mlrcCommUsb;
    } else {
      comm = mlrcCommWifi;
    }
    if (!viaBluetooth && peer.address == 'IPv4 address unavailable') {
      _logEvent(
        '[Network error] The selected peer did not advertise an IPv4 address.',
      );
      return;
    }
    int localPresencePort = 0;
    if (!viaBluetooth) {
      try {
        localPresencePort = _peerDiscovery.port;
      } on StateError {
        _logEvent(
          '[Network error] Local peer discovery is not running any more. '
          'Toggle Peer Discovery on, then press Start again.',
        );
        return;
      }
    }

    final String peerDataAddress;
    final int peerDataPort;
    final int localDataPort;
    if (viaBluetooth) {
      peerDataAddress = peer.address;
      peerDataPort = 0;
      localDataPort = 0;
      if (Platform.isAndroid) {
        _logEvent(
          '[Bluetooth] Opening the SPP server and the local relay bridge '
          '(the Kotlin plugin owns the Bluetooth socket; the PC connects '
          'to this phone, so approve any pairing prompts).',
        );
        try {
          await _bluetoothChannel.invokeMethod<void>('startBtServer');
        } on PlatformException catch (error) {
          _logEvent(
            '[Bluetooth] Could not open the SPP server: ${error.message} '
            'Turn Bluetooth on, pair the PC, then grant the permission '
            'with: adb shell pm grant com.example.screen_mirror '
            'android.permission.BLUETOOTH_CONNECT',
          );
          return;
        }
      }
      _logEvent(
        '[Bluetooth] $mode session towards $peerDataAddress armed; the '
        'RFCOMM link completes when the peer connects, which can take a '
        'few seconds.',
      );
    } else {
      final candidateText = peer.allAddresses.isEmpty
          ? peer.address
          : peer.allAddresses.join(', ');
      _logEvent(
        '[Network] Presence handshake for "${peer.id}" '
        '(candidates: $candidateText, port ${peer.port})...',
      );
      String reachableAddress;
      try {
        reachableAddress = await verifyPeerReachability(peer);
      } catch (error) {
        if (viaUsbTunnel) {
          _logEvent(
            '[Network error] The USB tunnel probe for "${peer.id}" failed: '
            '$error Keep the cable attached and the phone unlocked, make sure '
            'the peer app is running with discovery on, and (on the desktop '
            'side) toggle peer discovery once more so the adb tunnel rules '
            'are reapplied for this device.',
          );
        } else {
          _logEvent(
            '[Network error] Cannot reach "${peer.id}" on port ${peer.port}. '
            '$error Verify the peer is running MLRC ACCS with discovery on, '
            'both devices share one Wi-Fi network, and the Windows firewall '
            'allows inbound UDP and TCP on port ${peer.port} (the Wi-Fi '
            'network profile should be Private).',
          );
        }
        return;
      }
      if (reachableAddress != peer.address) {
        _logEvent(
          '[Network] Preferred ${peer.address} did not answer; the presence '
          'handshake succeeded on $reachableAddress instead. Using it.',
        );
        peer = DiscoveredNode(
          id: peer.id,
          address: reachableAddress,
          transport: peer.transport,
          port: peer.port,
          status: peer.status,
          allAddresses: peer.allAddresses,
        );
      }
      _logEvent(
        '[Network] Reachability to $reachableAddress:${peer.port} confirmed.',
      );
      localDataPort = viaUsbTunnel
          ? LocalPeerDiscovery.usbTunnelDataPort
          : localPresencePort;
      peerDataAddress = viaUsbTunnel ? '127.0.0.1' : peer.address;
      if (!viaUsbTunnel) {
        peerDataPort = peer.port;
      } else if (mode == 'Receive') {
        peerDataPort = LocalPeerDiscovery.usbTunnelDataPort;
      } else if (Platform.isAndroid) {
        peerDataPort = LocalPeerDiscovery.usbTunnelPhoneConnectPort;
      } else {
        peerDataPort = LocalPeerDiscovery.usbTunnelHostConnectPort;
      }
    }

    try {
      if (mode == 'Transmit' && e2ePayload == null) {
        _logEvent(
          '[Capture] Starting capture for this session. On Android, approve '
          'the system prompt once; subsequent frames reuse that permission.',
        );
        await _screenCaptureService.startContinuousCapture();
      }
      final transport = RustTransport();
      _transportLabel = viaBluetooth
          ? 'Rust Bluetooth RFCOMM'
          : viaUsbTunnel
          ? 'Rust USB tunnel'
          : 'Rust UDP';
      // Wi-Fi datagrams get the realtime send contract (one attempt, count
      // loss); reliable streams retry safely, so they keep the plain path.
      transport.setRealtimeFrames(comm == mlrcCommWifi);
      if (viaBluetooth) {
        // Android: Rust connects to the Kotlin relay's abstract socket, so it
        // wants the relay name, not the peer's BD_ADDR (Kotlin is the side
        // that accepts the PC's incoming RFCOMM connection). Windows: Rust
        // dials the peer's BD_ADDR directly over SPP.
        transport.startBluetooth(
          transmitting: mode == 'Transmit',
          address: Platform.isAndroid ? _btRelaySocketName : peerDataAddress,
        );
      } else {
        transport.start(
          transmitting: mode == 'Transmit',
          localPort: localDataPort,
          peerAddress: peerDataAddress,
          peerPort: peerDataPort,
          tunnel: viaUsbTunnel,
        );
      }
      _logEvent(
        '[Transport] ${mode == 'Transmit' ? 'Transmitter' : 'Receiver'} '
        'session active: '
        '${viaBluetooth ? 'Bluetooth RFCOMM $peerDataAddress' : '$localDataPort <-> $peerDataAddress:$peerDataPort'}.',
      );
      setState(() {
        _rustTransport = transport;
        _isStreaming = true;
        _activeMode = mode;
        _sessionComm = comm;
        _sessionPeerId = peer.id;
      });
      _lastLoggedSentBytes = 0;
      _receiveStartedAt = mode == 'Receive' ? DateTime.now() : null;
      _receivedFrameCount = 0;
      _lastReceivedFrameAt = null;
      _loggedReceiveTimeout = false;
      _queueFullLogged = false;
      _captureErrorLogged = false;
      _videoDecodeErrorLogged = false;
      _logEvent(
        '[Network] $_transportLabel $mode session started'
        '${viaBluetooth ? ' towards $peerDataAddress' : '; local port $localDataPort, peer $peerDataAddress:$peerDataPort'}.',
      );
      if (mode == 'Receive') {
        _logEvent(
          viaBluetooth
              ? '[Network] Listening for $_transportLabel frames from '
                    '$peerDataAddress.'
              : '[Network] Listening for $_transportLabel frames from '
                    '$peerDataAddress:$peerDataPort.',
        );
        try {
          transport.startVideoDecoder();
          _logEvent(
            '[Video] H.264 receiver armed; MVID frames are decoded and '
            'rendered, JPEG frames still display as before.',
          );
        } catch (error) {
          _logEvent('[Video] Could not start the H.264 decoder: $error');
        }
      }
      _receivePollTimer = Timer.periodic(
        const Duration(milliseconds: 40),
        (_) => _pollTransport(transport, mode, peer),
      );

      if (mode == 'Transmit') {
        if (e2ePayload != null) {
          transport.sendFrame(e2ePayload);
          _logEvent(
            '[E2E] Injected ${e2ePayload.length} bytes over '
            '$_transportLabel.',
          );
          return;
        }
        _stillImageMode = false;
        _appliedProfileKey = '';
        _videoTxActive = false;
        final profile = _initialVideoProfile(comm);
        try {
          transport.startVideoEncoder(
            bitrateKbps: profile.bitrateKbps,
            fps: profile.fps,
            gopFrames: profile.gopFrames,
            maxWidth: profile.maxWidth,
            maxHeight: profile.maxHeight,
          );
          _videoTxActive = true;
          _appliedProfileKey = _profileKey(profile);
          _logEvent(
            '[Video] H.264 encoder armed: ${profile.maxWidth}x'
            '${profile.maxHeight} cap, ${profile.fps} fps target, '
            '${profile.bitrateKbps} kbps.',
          );
        } catch (error) {
          _videoTxActive = false;
          _logEvent(
            '[Video] H.264 encoder unavailable: $error This session '
            'streams JPEG stills instead.',
          );
        }
        unawaited(_captureScreen());
        _retuneCaptureTimer();
        _logEvent(
          '[Capture] Continuous capture armed: the next frame is captured '
          'as soon as the previous capture finishes (video sessions target '
          'about 16 fps, JPEG fallback about 4 fps; Android is limited by '
          'screencap speed).',
        );
        _policyTimer = Timer.periodic(
          const Duration(seconds: 1),
          (_) => unawaited(_policyTick()),
        );
      }
    } catch (error) {
      if (mounted) {
        await _stopWatcher();
        _logEvent('[Network error] Could not start $mode: $error');
      }
    }
  }

  /// (bitrate kbps, fps, GOP frames, width cap, height cap) the encoder
  /// starts with for a fresh session on [comm]; the policy timer then
  /// re-tunes from live measurements.
  ({int bitrateKbps, int fps, int gopFrames, int maxWidth, int maxHeight})
  _initialVideoProfile(int comm) {
    if (comm == mlrcCommUsb) {
      return (
        bitrateKbps: 4000,
        fps: 16,
        gopFrames: 32,
        maxWidth: 1280,
        maxHeight: 720,
      );
    }
    if (comm == mlrcCommBluetooth) {
      return (
        bitrateKbps: 1200,
        fps: 12,
        gopFrames: 24,
        maxWidth: 854,
        maxHeight: 480,
      );
    }
    return (
      bitrateKbps: 2500,
      fps: 15,
      gopFrames: 30,
      maxWidth: 1280,
      maxHeight: 720,
    );
  }

  String _profileKey(
    ({int bitrateKbps, int fps, int gopFrames, int maxWidth, int maxHeight})
    profile,
  ) =>
      '${profile.maxWidth}x${profile.maxHeight}@${profile.fps}fps/'
      '${profile.bitrateKbps}kbps/gop${profile.gopFrames}';

  /// Paces the capture loop: ~16 fps with live video, 1 fps in policy-mandated
  /// still mode, 4 fps on the JPEG fallback.
  void _retuneCaptureTimer() {
    _streamTimer?.cancel();
    _streamTimer = null;
    if (!_isStreaming || _activeMode != 'Transmit' || !mounted) return;
    final interval = _stillImageMode
        ? const Duration(seconds: 1)
        : _videoTxActive
        ? const Duration(milliseconds: 60)
        : const Duration(milliseconds: 250);
    _streamTimer = Timer.periodic(interval, (_) {
      if (_isStreaming && _activeMode == 'Transmit' && !_isCapturing) {
        unawaited(_captureScreen(periodic: true));
      }
    });
  }

  Future<void> _stopWatcher() async {
    if (_isStopping) return;
    _isStopping = true;
    _receivePollTimer?.cancel();
    _receivePollTimer = null;
    _streamTimer?.cancel();
    _streamTimer = null;
    _policyTimer?.cancel();
    _policyTimer = null;
    _queueFullLogged = false;
    _captureErrorLogged = false;
    _videoTxActive = false;
    _stillImageMode = false;
    final wasBluetooth = _sessionComm == mlrcCommBluetooth;
    _sessionComm = null;
    _sessionPeerId = null;
    _rustTransport?.stop();
    _rustTransport = null;
    if (wasBluetooth && Platform.isAndroid) {
      try {
        await _bluetoothChannel.invokeMethod<void>('stopBt');
      } catch (error) {
        AppLog.line('[Bluetooth] Could not stop the RFCOMM relay: $error');
      }
    }
    try {
      await _screenCaptureService.stopContinuousCapture();
    } catch (error) {
      AppLog.line('[Capture] Could not stop Android screen capture: $error');
    }
    _receiveStartedAt = null;
    _loggedReceiveTimeout = false;
    _lastLoggedSentBytes = 0;
    if (!mounted) {
      _isStopping = false;
      return;
    }
    setState(() {
      _isStreaming = false;
      _activeMode = 'Standby';
    });
    _logEvent('Watcher stopped.');
    // Rust teardown returns immediately so the UI remains responsive. Keep a
    // new start out of the short socket-release window, especially for the
    // fixed UDP/ADB ports.
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    if (mounted) {
      setState(() => _isStopping = false);
    }
  }

  void _pollTransport(
    RustTransport transport,
    String mode,
    DiscoveredNode peer,
  ) {
    try {
      final frame = transport.pollFrame();
      if (frame != null) {
        if (!mounted) return;
        _receiveStartedAt = DateTime.now();
        _loggedReceiveTimeout = false;
        _receivedFrameCount += 1;
        _lastReceivedFrameAt = DateTime.now().toIso8601String();
        if (frame.length >= 9 &&
            utf8.decode(frame.sublist(0, 9), allowMalformed: true) ==
                'MLRC-E2E-') {
          AppLog.line(
            '[E2E] Received ${frame.length} transport test bytes over '
            '$_transportLabel.',
          );
        } else if (_isVideoFrame(frame)) {
          _handleVideoFrame(transport, frame);
        } else {
          setState(() {
            _screenshot = frame;
            _screencapCount++;
            _lastScreencapTime = DateTime.now().toLocal().toString().substring(
              11,
              19,
            );
          });
        }
        // One log line per second keeps the terminal readable at video rate.
        if (DateTime.now().difference(_lastFrameLogAt) >=
            const Duration(seconds: 1)) {
          _lastFrameLogAt = DateTime.now();
          _logEvent(
            '[Network] Received frame (${frame.length} bytes) over $_transportLabel.',
          );
        }
      }
      if (mode == 'Transmit') {
        final acknowledgedBytes = transport.acknowledgedBytes;
        if (acknowledgedBytes > _lastLoggedSentBytes) {
          final delta = acknowledgedBytes - _lastLoggedSentBytes;
          _lastLoggedSentBytes = acknowledgedBytes;
          _logEvent(
            '[Network] Transmit worker processed $delta frame bytes for '
            '${peer.address}:${peer.port}; check receiver frame logs for delivery.',
          );
        }
      } else {
        final startedAt = _receiveStartedAt;
        if (!_loggedReceiveTimeout &&
            startedAt != null &&
            DateTime.now().difference(startedAt) >=
                const Duration(seconds: 10)) {
          _loggedReceiveTimeout = true;
          _logEvent(
            '[Network warning] No $_transportLabel frame received in 10 seconds. Check that the peer is transmitting to this device’s advertised address and that the link (Wi-Fi/firewall, or the USB tunnel) is up.',
          );
        }
      }
    } catch (error) {
      unawaited(_stopWatcher());
      _logEvent(
        '[Network error] $_transportLabel $mode session failed: $error',
      );
    }
  }

  /// H.264 video frames carry the 20-byte "MVID" header added by the Rust
  /// encoder; anything else is the legacy JPEG still path.
  static bool _isVideoFrame(Uint8List frame) =>
      frame.length > 20 &&
      frame[0] == 0x4D &&
      frame[1] == 0x56 &&
      frame[2] == 0x49 &&
      frame[3] == 0x44;

  void _handleVideoFrame(RustTransport transport, Uint8List frame) {
    try {
      final decoded = transport.decodeVideoFrame(frame);
      if (decoded == null) {
        // Jitter buffering or a skipped gap; nothing to draw yet.
        return;
      }
      _videoDecodeErrorLogged = false;
      ui.decodeImageFromPixels(
        decoded.rgba,
        decoded.width,
        decoded.height,
        ui.PixelFormat.rgba8888,
        (image) {
          if (!mounted) {
            image.dispose();
            return;
          }
          setState(() {
            _videoFrame?.dispose();
            _videoFrame = image;
            _screencapCount++;
            _lastScreencapTime = DateTime.now().toLocal().toString().substring(
              11,
              19,
            );
          });
        },
      );
    } catch (error) {
      if (!_videoDecodeErrorLogged) {
        _videoDecodeErrorLogged = true;
        _logEvent(
          '[Video error] Could not decode an H.264 frame: $error Further '
          'decode errors this session are counted quietly.',
        );
      }
    }
  }

  // --- fallback policy (transmitter side) ----------------------------------

  static bool _nodeMatchesComm(DiscoveredNode node, int comm) {
    if (comm == mlrcCommUsb) {
      return node.transport == _usbTransportName;
    }
    if (comm == mlrcCommBluetooth) {
      return node.transport == _btTransportName;
    }
    return node.transport != _usbTransportName &&
        node.transport != _btTransportName;
  }

  DiscoveredNode? _nodeForComm(int comm) {
    final all = [..._networkNodes, ..._adbNodes, ..._btNodes];
    // Prefer the peer backing the picker selection or the live session.
    for (final node in all) {
      if ((node.id == _selectedPeerId || node.id == _sessionPeerId) &&
          _nodeMatchesComm(node, comm)) {
        return node;
      }
    }
    for (final node in all) {
      if (_nodeMatchesComm(node, comm)) return node;
    }
    return null;
  }

  static String _commLabel(int comm) {
    if (comm == mlrcCommUsb) return 'USB (ADB tunnel)';
    if (comm == mlrcCommBluetooth) return 'Bluetooth (RFCOMM)';
    return 'Wi-Fi (Rust UDP)';
  }

  /// Runs the Rust cost/hysteresis engine once per second and acts on its
  /// verdict: encoder re-tune, still-image degradation, or transport
  /// handover. Runs only while transmitting; the receiver side switches
  /// manually in v1.
  Future<void> _policyTick() async {
    final transport = _rustTransport;
    final comm = _sessionComm;
    if (transport == null || comm == null) return;
    if (!_isStreaming || _activeMode != 'Transmit' || _policyBusy) return;
    _policyBusy = true;
    try {
      LinkMetricsSnapshot? stats;
      try {
        stats = transport.linkStats();
      } catch (_) {
        stats = null;
      }
      if (stats != null && !stats.isStale) {
        _linkMetricsByComm[comm] = stats;
      }
      final currentMetrics = _linkMetricsByComm[comm];
      final candidates = <PolicyCandidate>[
        PolicyCandidate(
          comm: comm,
          state: currentMetrics == null
              ? mlrcCandidatePrior
              : mlrcCandidateMeasured,
          metrics: currentMetrics,
        ),
      ];
      // Cross-transport handover stays disabled until candidates are tied to
      // the same device identity and measured. A paired Bluetooth headset is
      // discoverable but is not a valid fallback target for the selected peer.

      final PolicyDecision decision;
      try {
        decision = transport.evaluatePolicy(
          currentComm: comm,
          currentMetrics: currentMetrics,
          candidates: candidates,
        );
      } catch (error) {
        _policyTimer?.cancel();
        _policyTimer = null;
        _logEvent(
          '[Policy error] Evaluation failed: $error Automatic fallback is '
          'paused for this session; streaming keeps running.',
        );
        return;
      }

      if (decision.stillImageMode) {
        if (!_stillImageMode) {
          _stillImageMode = true;
          _retuneCaptureTimer();
          _logEvent(
            '[Policy] ${decision.reason} Encoding is paused: one JPEG '
            'still per second until the link recovers.',
          );
        }
      } else if (_videoTxActive) {
        final key =
            '${decision.maxWidth}x${decision.maxHeight}@${decision.fps}fps/'
            '${decision.bitrateKbps}kbps/gop${decision.gopFrames}';
        if (key != _appliedProfileKey) {
          final applied = transport.applyVideoProfile(
            bitrateKbps: decision.bitrateKbps,
            fps: decision.fps,
            gopFrames: decision.gopFrames,
            maxWidth: decision.maxWidth,
            maxHeight: decision.maxHeight,
          );
          if (applied) {
            _appliedProfileKey = key;
            final resumedFromStills = _stillImageMode;
            _stillImageMode = false;
            _retuneCaptureTimer();
            _logEvent(
              '[Policy] ${resumedFromStills ? 'Resuming H.264' : 'Encoder re-tuned'}: '
              '$key (${decision.reason})',
            );
          }
        } else if (_stillImageMode) {
          _stillImageMode = false;
          _retuneCaptureTimer();
          try {
            transport.forceVideoKeyframe();
          } catch (_) {
            // The GOP will carry a keyframe soon; missing IDR is recoverable.
          }
          _logEvent(
            '[Policy] ${decision.reason} Link recovered: resuming H.264 '
            'at the last measured profile.',
          );
        }
      }

      final target = decision.switchToComm;
      if (target == null || target == comm) return;
      final node = _nodeForComm(target);
      if (node == null) {
        _logEvent(
          '[Policy] ${decision.reason} But no known peer matches '
          '${_commLabel(target)}; staying on ${_commLabel(comm)}.',
        );
        return;
      }
      final fallbackNode = _nodeForComm(comm);
      _logEvent(
        '[Policy] ${decision.reason} Handing over from ${_commLabel(comm)} '
        'to ${_commLabel(target)} ("${node.id}").',
      );
      setState(() => _selectedPeerId = node.id);
      await _stopWatcher();
      if (!mounted) return;
      await _startSession('Transmit', node);
      if (_isStreaming && _sessionComm == target) {
        try {
          _rustTransport?.forceVideoKeyframe();
        } catch (_) {
          // Encoder may have failed to arm; the still fallback covers this.
        }
        return;
      }
      // The handover never came up (the candidate vanished at the last
      // moment, e.g. a phantom USB node without the cable). Do not strand
      // the user: resume the previous transport on its old peer. Rust's
      // switch dwell (6 s) keeps this from oscillating.
      _logEvent(
        '[Policy] The handover to ${_commLabel(target)} did not come up. '
        'Trying to resume ${_commLabel(comm)} on the previous peer.',
      );
      if (fallbackNode == null) {
        _logEvent(
          '[Policy] No peer is left for ${_commLabel(comm)}; the session '
          'is stopped. Select a peer and start transmitting again.',
        );
        return;
      }
      if (!mounted) return;
      setState(() => _selectedPeerId = fallbackNode.id);
      await _startSession('Transmit', fallbackNode);
      if (_isStreaming) {
        try {
          _rustTransport?.forceVideoKeyframe();
        } catch (_) {
          // Same as above: the next GOP carries a keyframe anyway.
        }
        _logEvent('[Policy] Session restored on ${_commLabel(comm)}.');
      }
    } finally {
      _policyBusy = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text(
          _showDebugPanel
              ? 'AV Watcher Control Terminal [DEBUG MODE]'
              : 'AV Watcher Control Terminal',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        backgroundColor: _showDebugPanel
            ? const Color(0xFF7C2D12)
            : const Color(0xFF1E293B),
        elevation: 0,
      ),
      body: Padding(
        padding: const EdgeInsets.all(16.0),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 900;
            final isAndroid =
                Theme.of(context).platform == TargetPlatform.android;
            if (compact) {
              return _buildCompactDashboard(isAndroid: isAndroid);
            }
            return Flex(
              direction: Axis.horizontal,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Left Column: Main Dashboard Control & Terminal
                Expanded(
                  flex: 3,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      // Status Cards Header
                      Row(
                        children: [
                          Expanded(
                            child: _buildStatusCard(
                              'Operation Mode',
                              _activeMode,
                              Icons.settings_input_component,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _buildStatusCard(
                              'Comm Channel',
                              _commType,
                              _commIcon,
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: _buildStatusCard(
                              'Status',
                              _isStreaming ? 'ACTIVE' : 'IDLE',
                              _isStreaming
                                  ? Icons.fiber_manual_record
                                  : Icons.pause_circle_outline,
                              color: _isStreaming
                                  ? Colors.greenAccent
                                  : Colors.orangeAccent,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 16),

                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'Peer / channel',
                              style: TextStyle(fontWeight: FontWeight.bold),
                            ),
                          ),
                          TextButton.icon(
                            onPressed: _isStreaming
                                ? null
                                : _toggleDeviceDiscovery,
                            icon: Icon(
                              _isDiscovering ? Icons.stop : Icons.search,
                              size: 16,
                            ),
                            label: Text(
                              _isDiscovering ? 'Stop discovery' : 'Discover',
                            ),
                          ),
                        ],
                      ),
                      if (_networkNodes.isEmpty &&
                          _adbNodes.isEmpty &&
                          _btNodes.isEmpty)
                        const Text(
                          'Start discovery, then select a Wi-Fi, USB, or Bluetooth peer.',
                          style: TextStyle(color: Colors.white60, fontSize: 12),
                        )
                      else
                        DropdownButtonFormField<String>(
                          key: ValueKey(_selectedPeerId),
                          initialValue: _selectedPeerId,
                          decoration: const InputDecoration(
                            isDense: true,
                            border: OutlineInputBorder(),
                          ),
                          hint: const Text('Select a discovered peer'),
                          items: _peerPickerItems()
                              .map(
                                (node) => DropdownMenuItem(
                                  value: node.id,
                                  child: Text(
                                    _nodeLabel(node),
                                    overflow: TextOverflow.ellipsis,
                                  ),
                                ),
                              )
                              .toList(),
                          onChanged: _isStreaming
                              ? null
                              : (peerId) =>
                                    setState(() => _selectedPeerId = peerId),
                        ),
                      Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: _manualAddressController,
                              enabled: !_isStreaming,
                              onFieldSubmitted: (_) => _addManualPeer(),
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 13,
                              ),
                              decoration: const InputDecoration(
                                isDense: true,
                                border: OutlineInputBorder(),
                                hintText: 'Manual peer IPv4 or Bluetooth MAC',
                                hintStyle: TextStyle(
                                  color: Colors.white38,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          FilledButton.tonalIcon(
                            onPressed: _isStreaming ? null : _addManualPeer,
                            icon: const Icon(Icons.add_link, size: 16),
                            label: const Text('Add'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      if (isAndroid) ...[
                        OutlinedButton.icon(
                          onPressed: _isStreaming ? null : _addUsbHostPeer,
                          icon: const Icon(Icons.usb, size: 16),
                          label: const Text('USB host (ADB tunnel)'),
                        ),
                        const SizedBox(height: 8),
                      ],
                      const Text(
                        'Transmitting captures continuously while the session is active; while discovery runs, the USB (ADB tunnel) peer for an attached phone is detected and kept automatically.',
                        style: TextStyle(color: Colors.white60, fontSize: 11),
                      ),
                      const SizedBox(height: 12),

                      // Action Buttons
                      Row(
                        children: [
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: _isStopping
                                  ? null
                                  : () => _toggleWatcher('Transmit'),
                              icon: Icon(
                                _isStreaming && _activeMode == 'Transmit'
                                    ? Icons.stop
                                    : Icons.upload,
                              ),
                              label: Text(
                                _isStopping
                                    ? 'Stopping...'
                                    : _isStreaming && _activeMode == 'Transmit'
                                    ? 'Stop Transmitting'
                                    : 'Start Transmitting',
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor:
                                    _isStreaming && _activeMode == 'Transmit'
                                    ? Colors.redAccent
                                    : Colors.blueAccent,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 14,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: ElevatedButton.icon(
                              onPressed: _isStopping
                                  ? null
                                  : () => _toggleWatcher('Receive'),
                              icon: Icon(
                                _isStreaming && _activeMode == 'Receive'
                                    ? Icons.stop
                                    : Icons.download,
                              ),
                              label: Text(
                                _isStopping
                                    ? 'Stopping...'
                                    : _isStreaming && _activeMode == 'Receive'
                                    ? 'Stop Receiving'
                                    : 'Start Receiving',
                              ),
                              style: ElevatedButton.styleFrom(
                                backgroundColor:
                                    _isStreaming && _activeMode == 'Receive'
                                    ? Colors.redAccent
                                    : Colors.teal,
                                padding: const EdgeInsets.symmetric(
                                  vertical: 14,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 20),

                      if (_videoFrame != null || _screenshot != null) ...[
                        Text(
                          'Last frame (#$_screencapCount, $_lastScreencapTime)',
                          style: const TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 13,
                          ),
                        ),
                        const SizedBox(height: 8),
                        SizedBox(
                          height: compact ? 100 : 150,
                          child: Center(
                            child: _videoFrame != null
                                ? RawImage(
                                    image: _videoFrame!,
                                    fit: BoxFit.contain,
                                  )
                                : Image.memory(
                                    _screenshot!,
                                    fit: BoxFit.contain,
                                  ),
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],

                      // Terminal Console Header
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          const Text(
                            'Event Stream Terminal',
                            style: TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 16,
                            ),
                          ),
                          TextButton.icon(
                            onPressed: () => setState(() => _logs.clear()),
                            icon: const Icon(Icons.clear_all, size: 16),
                            label: const Text('Clear Logs'),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),

                      // Terminal Console Box
                      Expanded(
                        child: Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: Colors.black54,
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(color: Colors.white12),
                          ),
                          child: ListView.builder(
                            controller: _scrollController,
                            itemCount: _logs.length,
                            itemBuilder: (context, index) {
                              final log = _logs[index];
                              Color textColor = Colors.white70;
                              if (log.contains('Network')) {
                                textColor = const Color(0xFF38BDF8);
                              }
                              if (log.contains('Display HAL')) {
                                textColor = const Color(0xFF4ADE80);
                              }
                              if (log.contains('System') ||
                                  log.contains('Debug')) {
                                textColor = const Color(0xFFFACC15);
                              }

                              return Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 2.0,
                                ),
                                child: Text(
                                  log,
                                  style: TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: 13,
                                    color: textColor,
                                  ),
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                // Right Column: Conditional Debug Panel (Only shows if SHOW_DEBUG_PANEL is true)
                if (_showDebugPanel) ...[
                  SizedBox(width: compact ? 0 : 16, height: compact ? 16 : 0),
                  Expanded(
                    flex: 2,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Text(
                          'Debug Inspector Panel',
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            fontSize: 16,
                            color: Colors.amberAccent,
                          ),
                        ),
                        const SizedBox(height: 8),

                        // Network discovery panel
                        Container(
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: const Color(0xFF1E293B),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: Colors.amber.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(
                                children: [
                                  const Expanded(
                                    child: Text(
                                      'Available MLRC peers',
                                      style: TextStyle(
                                        fontWeight: FontWeight.bold,
                                        fontSize: 13,
                                      ),
                                    ),
                                  ),
                                  TextButton.icon(
                                    onPressed: _toggleDeviceDiscovery,
                                    icon: Icon(
                                      _isDiscovering
                                          ? Icons.stop
                                          : Icons.search,
                                      size: 16,
                                    ),
                                    label: Text(
                                      _isDiscovering ? 'Stop' : 'Discover',
                                    ),
                                  ),
                                ],
                              ),
                              const Text(
                                'Discovers opted-in MLRC apps on this LAN; desktop hosts also list USB-connected Android devices with ADB.',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: Colors.white60,
                                ),
                              ),
                              const Divider(color: Colors.white24),
                              if (_networkNodes.isEmpty &&
                                  _adbDevices.isEmpty &&
                                  _btNodes.isEmpty)
                                Text(
                                  _isDiscovering
                                      ? isAndroid
                                            ? 'Searching for peers...'
                                            : 'Searching for peers and USB devices...'
                                      : 'Discovery has not been started.',
                                  style: const TextStyle(
                                    fontSize: 12,
                                    color: Colors.white60,
                                  ),
                                ),
                              ..._networkNodes.map(
                                (node) => _buildNodeRow(
                                  Icons.wifi,
                                  node.id,
                                  '${node.address}:${node.port}',
                                ),
                              ),
                              ..._adbDevices.map(
                                (device) => _buildNodeRow(
                                  Icons.usb,
                                  device.description,
                                  '${device.serial} (${device.status})',
                                ),
                              ),
                              ..._btNodes.map(
                                (node) => _buildNodeRow(
                                  Icons.bluetooth,
                                  node.id,
                                  'RFCOMM ${node.address}',
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 16),

                        // User-triggered screen capture preview
                        Expanded(
                          child: Container(
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: const Color(0xFF1E293B),
                              borderRadius: BorderRadius.circular(8),
                              border: Border.all(
                                color: Colors.amber.withValues(alpha: 0.3),
                              ),
                            ),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    const Expanded(
                                      child: Text(
                                        'Current screen preview',
                                        style: TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                        ),
                                      ),
                                    ),
                                    TextButton.icon(
                                      onPressed: _isCapturing
                                          ? null
                                          : _captureScreen,
                                      icon: _isCapturing
                                          ? const SizedBox(
                                              width: 14,
                                              height: 14,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            )
                                          : const Icon(
                                              Icons.camera_alt,
                                              size: 16,
                                            ),
                                      label: Text(
                                        _isCapturing ? 'Capturing' : 'Capture',
                                      ),
                                    ),
                                  ],
                                ),
                                const Divider(color: Colors.white24),
                                Expanded(
                                  child: Center(
                                    child: Container(
                                      width: double.infinity,
                                      height: double.infinity,
                                      decoration: BoxDecoration(
                                        color: Colors.black,
                                        borderRadius: BorderRadius.circular(6),
                                        border: Border.all(
                                          color: Colors.white10,
                                        ),
                                      ),
                                      child:
                                          (_videoFrame == null &&
                                              _screenshot == null)
                                          ? const Center(
                                              child: Text(
                                                'Capture starts only when requested.\nPreview stays in memory.',
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  color: Colors.white60,
                                                ),
                                              ),
                                            )
                                          : ClipRRect(
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                              child: _videoFrame != null
                                                  ? RawImage(
                                                      image: _videoFrame!,
                                                      fit: BoxFit.contain,
                                                    )
                                                  : Image.memory(
                                                      _screenshot!,
                                                      fit: BoxFit.contain,
                                                      errorBuilder:
                                                          (
                                                            context,
                                                            error,
                                                            stackTrace,
                                                          ) => const Center(
                                                            child: Text(
                                                              'Could not display captured image.',
                                                            ),
                                                          ),
                                                    ),
                                            ),
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  _screencapCount == 0
                                      ? 'Last capture: Never'
                                      : 'Capture #$_screencapCount at $_lastScreencapTime',
                                  style: const TextStyle(
                                    fontSize: 11,
                                    color: Colors.white60,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildCompactDashboard({required bool isAndroid}) {
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.maxWidth.isFinite || constraints.maxWidth <= 8) {
          return const SizedBox.shrink();
        }
        final cardWidth = (constraints.maxWidth - 8) / 2;
        return SingleChildScrollView(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  SizedBox(
                    width: cardWidth,
                    child: _buildStatusCard(
                      'Operation Mode',
                      _activeMode,
                      Icons.settings_input_component,
                    ),
                  ),
                  SizedBox(
                    width: cardWidth,
                    child: _buildStatusCard(
                      'Comm Channel',
                      _commType,
                      _commIcon,
                    ),
                  ),
                  SizedBox(
                    width: cardWidth,
                    child: _buildStatusCard(
                      'Status',
                      _isStreaming ? 'ACTIVE' : 'IDLE',
                      _isStreaming
                          ? Icons.fiber_manual_record
                          : Icons.pause_circle_outline,
                      color: _isStreaming
                          ? Colors.greenAccent
                          : Colors.orangeAccent,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Peer / channel',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _isStreaming ? null : _toggleDeviceDiscovery,
                    icon: Icon(
                      _isDiscovering ? Icons.stop : Icons.search,
                      size: 16,
                    ),
                    label: Text(_isDiscovering ? 'Stop' : 'Discover'),
                  ),
                ],
              ),
              if (_networkNodes.isEmpty &&
                  _adbNodes.isEmpty &&
                  _btNodes.isEmpty)
                const Text(
                  'Start discovery, then select a Wi-Fi, USB, or Bluetooth peer.',
                  style: TextStyle(color: Colors.white60, fontSize: 12),
                )
              else
                DropdownButtonFormField<String>(
                  key: ValueKey(_selectedPeerId),
                  initialValue: _selectedPeerId,
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                  ),
                  hint: const Text('Select a discovered peer'),
                  items: _peerPickerItems()
                      .map(
                        (node) => DropdownMenuItem(
                          value: node.id,
                          child: Text(
                            _nodeLabel(node),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      )
                      .toList(),
                  onChanged: _isStreaming
                      ? null
                      : (peerId) => setState(() => _selectedPeerId = peerId),
                ),
              Row(
                children: [
                  Expanded(
                    child: TextFormField(
                      controller: _manualAddressController,
                      enabled: !_isStreaming,
                      onFieldSubmitted: (_) => _addManualPeer(),
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      decoration: const InputDecoration(
                        isDense: true,
                        border: OutlineInputBorder(),
                        hintText: 'Manual IPv4 or Bluetooth MAC',
                        hintStyle: TextStyle(
                          color: Colors.white38,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonalIcon(
                    onPressed: _isStreaming ? null : _addManualPeer,
                    icon: const Icon(Icons.add_link, size: 16),
                    label: const Text('Add'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (isAndroid) ...[
                OutlinedButton.icon(
                  onPressed: _isStreaming ? null : _addUsbHostPeer,
                  icon: const Icon(Icons.usb, size: 16),
                  label: const Text('USB host (ADB tunnel)'),
                ),
                const SizedBox(height: 4),
              ],
              const Text(
                'Transmitting captures continuously while a session is active.',
                style: TextStyle(color: Colors.white60, fontSize: 11),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _isStopping
                          ? null
                          : () => _toggleWatcher('Transmit'),
                      icon: Icon(
                        _isStreaming && _activeMode == 'Transmit'
                            ? Icons.stop
                            : Icons.upload,
                      ),
                      label: Text(
                        _isStopping
                            ? 'Stopping...'
                            : _isStreaming && _activeMode == 'Transmit'
                            ? 'Stop Transmitting'
                            : 'Start Transmitting',
                        maxLines: 2,
                        textAlign: TextAlign.center,
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor:
                            _isStreaming && _activeMode == 'Transmit'
                            ? Colors.redAccent
                            : Colors.blueAccent,
                        padding: const EdgeInsets.symmetric(
                          vertical: 12,
                          horizontal: 8,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: ElevatedButton.icon(
                      onPressed: _isStopping
                          ? null
                          : () => _toggleWatcher('Receive'),
                      icon: Icon(
                        _isStreaming && _activeMode == 'Receive'
                            ? Icons.stop
                            : Icons.download,
                      ),
                      label: Text(
                        _isStopping
                            ? 'Stopping...'
                            : _isStreaming && _activeMode == 'Receive'
                            ? 'Stop Receiving'
                            : 'Start Receiving',
                        maxLines: 2,
                        textAlign: TextAlign.center,
                      ),
                      style: ElevatedButton.styleFrom(
                        backgroundColor:
                            _isStreaming && _activeMode == 'Receive'
                            ? Colors.redAccent
                            : Colors.teal,
                        padding: const EdgeInsets.symmetric(
                          vertical: 12,
                          horizontal: 8,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _buildCompactEventLog(),
              if (_showDebugPanel) ...[
                const SizedBox(height: 16),
                _buildCompactInspector(isAndroid: isAndroid),
              ],
            ],
          ),
        );
      },
    );
  }

  Widget _buildCompactEventLog() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'Event Stream Terminal',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 16),
              ),
            ),
            TextButton.icon(
              onPressed: () => setState(() => _logs.clear()),
              icon: const Icon(Icons.clear_all, size: 16),
              label: const Text('Clear'),
            ),
          ],
        ),
        const SizedBox(height: 6),
        SizedBox(height: 280, child: _buildLogList()),
      ],
    );
  }

  Widget _buildLogList() {
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: Colors.black54,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white12),
      ),
      child: ListView.builder(
        controller: _scrollController,
        itemCount: _logs.length,
        itemBuilder: (context, index) {
          final log = _logs[index];
          final textColor = log.contains('Network')
              ? const Color(0xFF38BDF8)
              : log.contains('Display HAL')
              ? const Color(0xFF4ADE80)
              : log.contains('System') || log.contains('Debug')
              ? const Color(0xFFFACC15)
              : Colors.white70;
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(
              log,
              style: TextStyle(
                fontFamily: 'monospace',
                fontSize: 12,
                color: textColor,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildCompactInspector({required bool isAndroid}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Text(
          'Debug Inspector Panel',
          style: TextStyle(
            fontWeight: FontWeight.bold,
            fontSize: 16,
            color: Colors.amberAccent,
          ),
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Available MLRC peers',
                style: TextStyle(fontWeight: FontWeight.bold, fontSize: 13),
              ),
              const SizedBox(height: 6),
              if (_networkNodes.isEmpty &&
                  _adbDevices.isEmpty &&
                  _btNodes.isEmpty)
                Text(
                  _isDiscovering
                      ? isAndroid
                            ? 'Searching for peers...'
                            : 'Searching for peers and USB devices...'
                      : 'Discovery has not been started.',
                  style: const TextStyle(fontSize: 12, color: Colors.white60),
                ),
              ..._networkNodes.map(
                (node) => _buildNodeRow(
                  Icons.wifi,
                  node.id,
                  '${node.address}:${node.port}',
                ),
              ),
              ..._adbDevices.map(
                (device) => _buildNodeRow(
                  Icons.usb,
                  device.description,
                  '${device.serial} (${device.status})',
                ),
              ),
              ..._btNodes.map(
                (node) => _buildNodeRow(
                  Icons.bluetooth,
                  node.id,
                  'RFCOMM ${node.address}',
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        Container(
          height: 260,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: const Color(0xFF1E293B),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: Colors.amber.withValues(alpha: 0.3)),
          ),
          child: Column(
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Current screen preview',
                      style: TextStyle(fontWeight: FontWeight.bold),
                    ),
                  ),
                  TextButton.icon(
                    onPressed: _isCapturing ? null : _captureScreen,
                    icon: const Icon(Icons.camera_alt, size: 16),
                    label: Text(_isCapturing ? 'Capturing' : 'Capture'),
                  ),
                ],
              ),
              const Divider(color: Colors.white24),
              Expanded(
                child: Center(
                  child: _videoFrame != null
                      ? RawImage(image: _videoFrame!, fit: BoxFit.contain)
                      : _screenshot == null
                      ? const Text(
                          'Capture starts only when requested.\nPreview stays in memory.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 11, color: Colors.white60),
                        )
                      : Image.memory(_screenshot!, fit: BoxFit.contain),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                _screencapCount == 0
                    ? 'Last capture: Never'
                    : 'Capture #$_screencapCount at $_lastScreencapTime',
                style: const TextStyle(fontSize: 11, color: Colors.white60),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildNodeRow(IconData icon, String name, String details) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(icon, size: 14, color: Colors.amberAccent),
          const SizedBox(width: 6),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12),
                ),
                Text(
                  details,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 11, color: Colors.white60),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusCard(
    String title,
    String value,
    IconData icon, {
    Color color = Colors.white,
  }) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.white10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: Colors.white54),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: Colors.white54),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            value,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.bold,
              color: color,
            ),
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}
