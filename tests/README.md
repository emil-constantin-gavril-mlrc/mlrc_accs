# MLRC ACCS verification

- `run_unit.ps1` runs Rust tests, Flutter tests, and the Dart-to-Rust FFI transport test.
- Start one Windows `flutter run -d windows` and one Android `flutter run -d <serial>` debug session.
- `run_e2e.ps1 -WindowsVmUri <uri> -AndroidVmUri <uri>` runs physical-device bidirectional Wi-Fi, USB, and Bluetooth payload tests through the apps' debug VM extensions.
- `e2e/run_e2e.dart` is also runnable directly. `e2e/results/latest.json` records the latest completed matrix.

Expected E2E matrix:

| Transport | Windows -> Android | Android -> Windows |
|---|---:|---:|
| Wi-Fi UDP | required | required |
| USB ADB tunnel | required | required |
| Bluetooth RFCOMM | required | required |
