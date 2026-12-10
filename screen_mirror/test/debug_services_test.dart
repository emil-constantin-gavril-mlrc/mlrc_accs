import 'package:flutter_test/flutter_test.dart';
import 'package:screen_mirror/debug_services.dart';
import 'package:screen_mirror/peer_identity.dart';

void main() {
  test('self-discovery rejects addresses owned by the local host', () {
    expect(
      isLocalPeerAddress('192.168.1.140', {'192.168.1.140', '192.168.1.175'}),
      isTrue,
    );
    expect(
      isLocalPeerAddress('192.168.1.202', {'192.168.1.140', '192.168.1.175'}),
      isFalse,
    );
  });

  test('transport nodes cluster by persistent peer identity', () {
    final nodes = [
      const DiscoveredNode(
        id: 'wifi',
        address: '192.168.1.42',
        transport: 'Wi-Fi (mDNS)',
        port: 38421,
        nodeId: 'a3a3a3a3-a3a3-4a3a-8a3a-a3a3a3a3a3a3',
        displayName: 'Phone',
      ),
      const DiscoveredNode(
        id: 'usb',
        address: '127.0.0.1',
        transport: 'USB (ADB tunnel)',
        port: 38431,
        nodeId: 'a3a3a3a3-a3a3-4a3a-8a3a-a3a3a3a3a3a3',
        displayName: 'Phone',
      ),
      const DiscoveredNode(
        id: 'headphones',
        address: 'AA:BB:CC:DD:EE:FF',
        transport: 'Bluetooth (RFCOMM)',
        port: 0,
      ),
    ];

    final devices = groupPeerNodes(nodes);
    expect(devices, hasLength(2));
    expect(devices.first.displayName, 'Phone');
    expect(devices.first.channels, hasLength(2));
    expect(
      samePeerChannels(nodes, 'a3a3a3a3-a3a3-4a3a-8a3a-a3a3a3a3a3a3'),
      hasLength(2),
    );
  });

  test('identity announcement round-trips as an identity frame', () {
    const identity = PeerIdentity(
      nodeId: 'b4b4b4b4-b4b4-4b4b-8b4b-b4b4b4b4b4b4',
      displayName: 'Desktop',
    );
    final announcement = parseIdentityFrame(encodeIdentityFrame(identity));
    expect(announcement?.nodeId, identity.nodeId);
    expect(announcement?.displayName, identity.displayName);
  });

  test('cached endpoint identity resolves a transport on later discovery', () {
    const node = DiscoveredNode(
      id: 'BT Phone',
      address: 'aa:bb:cc:dd:ee:ff',
      transport: 'Bluetooth (RFCOMM)',
      port: 0,
    );
    const identity = PeerIdentityAnnouncement(
      nodeId: 'c5c5c5c5-c5c5-4c5c-8c5c-c5c5c5c5c5c',
      displayName: 'Phone',
    );

    final resolved = applyPeerIdentityBinding(node, {
      peerEndpointBindingKey(node): identity,
    });

    expect(resolved.nodeId, identity.nodeId);
    expect(groupPeerNodes([resolved]), hasLength(1));
  });

  group('parseAdbDevices', () {
    test('parses authorized and unauthorized devices', () {
      final devices = parseAdbDevices('''
List of devices attached
R58M123456A device product:demo model:Pixel_8 device:husky transport_id:1
R58M987654B unauthorized usb:1-2 transport_id:2
''');

      expect(devices, hasLength(2));
      expect(devices[0].serial, 'R58M123456A');
      expect(devices[0].status, 'device');
      expect(devices[0].description, 'Pixel 8');
      expect(devices[1].status, 'unauthorized');
    });

    test('accepts adb startup output before the device list', () {
      final devices = parseAdbDevices('''
* daemon started successfully
List of devices attached
emulator-5554 device product:sdk_gphone64_x86_64 model:Virtual_Device
''');

      expect(devices, hasLength(1));
      expect(devices.single.description, 'Virtual Device');
    });

    test('rejects output that is not an adb device list', () {
      expect(() => parseAdbDevices('adb failed'), throwsFormatException);
    });
  });
}
