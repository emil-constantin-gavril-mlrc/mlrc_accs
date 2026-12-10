import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path_provider/path_provider.dart';

class PeerIdentity {
  const PeerIdentity({required this.nodeId, required this.displayName});

  final String nodeId;
  final String displayName;

  Map<String, String> toJson() => {
    'node_id': nodeId,
    'display_name': displayName,
  };

  static Future<PeerIdentity> loadOrCreate() async {
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    final file = File(
      '${directory.path}${Platform.pathSeparator}mlrc_identity.json',
    );
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map) {
          final nodeId = decoded['node_id']?.toString();
          final displayName = decoded['display_name']?.toString();
          if (nodeId != null && _isUuid(nodeId)) {
            return PeerIdentity(
              nodeId: nodeId,
              displayName: displayName == null || displayName.isEmpty
                  ? Platform.localHostname
                  : displayName,
            );
          }
        }
      } on FormatException {
        // Replace a corrupt local identity below.
      }
    }

    final identity = PeerIdentity(
      nodeId: _newUuid(),
      displayName: Platform.localHostname,
    );
    await file.writeAsString(jsonEncode(identity.toJson()), flush: true);
    return identity;
  }

  static Future<Map<String, PeerIdentityAnnouncement>>
  loadEndpointBindings() async {
    final directory = await getApplicationSupportDirectory();
    final file = File(
      '${directory.path}${Platform.pathSeparator}mlrc_peer_bindings.json',
    );
    if (!await file.exists()) return const {};
    try {
      final decoded = jsonDecode(await file.readAsString());
      if (decoded is! Map) return const {};
      final bindings = <String, PeerIdentityAnnouncement>{};
      for (final entry in decoded.entries) {
        final value = entry.value;
        if (entry.key is! String || value is! Map) continue;
        try {
          bindings[entry.key as String] = PeerIdentityAnnouncement.parse(
            jsonEncode(value),
          );
        } on FormatException {
          // Ignore one corrupt entry instead of discarding all valid peers.
        }
      }
      return bindings;
    } on FormatException {
      return const {};
    }
  }

  static Future<void> saveEndpointBinding(
    String endpointKey,
    PeerIdentityAnnouncement identity,
  ) async {
    final bindings = Map<String, PeerIdentityAnnouncement>.of(
      await loadEndpointBindings(),
    );
    bindings[endpointKey] = identity;
    final directory = await getApplicationSupportDirectory();
    await directory.create(recursive: true);
    final file = File(
      '${directory.path}${Platform.pathSeparator}mlrc_peer_bindings.json',
    );
    final encoded = {
      for (final entry in bindings.entries)
        entry.key: jsonDecode(entry.value.encode()),
    };
    await file.writeAsString(jsonEncode(encoded), flush: true);
  }

  static bool _isUuid(String value) => RegExp(
    r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
  ).hasMatch(value);

  static String _newUuid() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    String hex(int byte) => byte.toRadixString(16).padLeft(2, '0');
    final parts = bytes.map(hex).toList();
    return '${parts.sublist(0, 4).join()}-${parts.sublist(4, 6).join()}-'
        '${parts.sublist(6, 8).join()}-${parts.sublist(8, 10).join()}-'
        '${parts.sublist(10).join()}';
  }
}

class PeerIdentityAnnouncement {
  const PeerIdentityAnnouncement({
    required this.nodeId,
    required this.displayName,
    this.protocolVersion = 2,
  });

  final String nodeId;
  final String displayName;
  final int protocolVersion;

  factory PeerIdentityAnnouncement.parse(String payload) {
    final decoded = jsonDecode(payload);
    if (decoded is! Map) {
      throw const FormatException('identity response is not an object');
    }
    final nodeId = decoded['node_id']?.toString();
    final displayName = decoded['display_name']?.toString();
    if (nodeId == null ||
        !PeerIdentity._isUuid(nodeId) ||
        displayName == null ||
        displayName.isEmpty) {
      throw const FormatException('identity response is missing node fields');
    }
    return PeerIdentityAnnouncement(
      nodeId: nodeId,
      displayName: displayName,
      protocolVersion:
          int.tryParse(decoded['protocol_version']?.toString() ?? '') ?? 1,
    );
  }

  String encode() => jsonEncode({
    'magic': 'MLRC-ACCS',
    'protocol_version': protocolVersion,
    'node_id': nodeId,
    'display_name': displayName,
  });
}

const String identityFramePrefix = 'MLID1:';

Uint8List encodeIdentityFrame(PeerIdentity identity) {
  final announcement = PeerIdentityAnnouncement(
    nodeId: identity.nodeId,
    displayName: identity.displayName,
  );
  return Uint8List.fromList(
    utf8.encode('$identityFramePrefix${announcement.encode()}'),
  );
}

PeerIdentityAnnouncement? parseIdentityFrame(Uint8List frame) {
  final prefix = utf8.encode(identityFramePrefix);
  if (frame.length <= prefix.length) return null;
  for (var index = 0; index < prefix.length; index += 1) {
    if (frame[index] != prefix[index]) return null;
  }
  final text = utf8.decode(frame.sublist(prefix.length), allowMalformed: false);
  return PeerIdentityAnnouncement.parse(text);
}
