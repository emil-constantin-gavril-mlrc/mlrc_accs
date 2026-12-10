# MLRC ACCS verification

- `run_unit.ps1` runs Rust tests, Flutter tests, and the Dart-to-Rust FFI transport test.
- Start one Windows `flutter run -d windows` and one Android `flutter run -d <serial>` debug session.
- `run_e2e.ps1 -WindowsVmUri <uri> -AndroidVmUri <uri>` runs physical-device bidirectional Wi-Fi, USB, and Bluetooth payload tests through the apps' debug VM extensions.
- The default E2E duration is 30 seconds per direction. It injects 16 KiB frames every 250 ms, requires sustained receiver progress, verifies Wi-Fi/USB/Bluetooth identity clustering, and records exact frame counts.
- The full matrix additionally disables Android Wi-Fi during an active stream, verifies coordinated USB fallback in both directions, and requires 30 seconds of post-outage receiver progress. Wi-Fi is restored even when a test fails.
- It also verifies coordinated Wi-Fi→USB and USB→Bluetooth migration in both directions, plus Bluetooth relay restart and reconnection followed by 30 seconds of sustained payload delivery.
- `e2e/run_e2e.dart` is also runnable directly. `e2e/results/latest.json` records the latest completed matrix.
- Targeted runs write `e2e/results/latest-targeted.json` without replacing the last complete matrix.

Expected E2E matrix:

| Transport | Windows -> Android | Android -> Windows |
|---|---:|---:|
| Wi-Fi UDP | required | required |
| USB ADB tunnel | required | required |
| Bluetooth RFCOMM | required | required |
