# MLRC ACCS

This repository contains a Flutter-based Windows/Android screen-sharing prototype. It captures and transmits screen frames over Wi-Fi, an ADB-backed USB tunnel, or paired-device Bluetooth RFCOMM. The active H.264 video pipeline falls back to JPEG still frames when the encoder is unavailable. The optional libusb bulk transport remains a standalone Rust backend option.

## Project purpose

The codebase is best understood as a UI-oriented prototype for a screen-sharing / remote-display system. It focuses on the operator experience and low-level signal flow modeling rather than a production-ready media stack. The interface exposes controls for:

- toggling between standby, transmit, and receive modes
- selecting an opted-in Wi-Fi or ADB-tunnel peer and starting a transmit or receive session
- observing transport activity in a live terminal log
- inspecting real local screen captures and discovered opted-in peers in debug mode

## Repository layout

- `architecture/ARCHITECTURE.puml` — UML class diagram of the current application, Rust FFI bridge, and transports
- `architecture/render_plantuml.mjs` — renders a PlantUML file to SVG through the configured `@plantuml/mcp-js` MCP server
- `screen_mirror/` — the Flutter application source
- `screen_mirror/packages/` — locally maintained compatibility copies of Android plugins that need Gradle updates
- `rust_backend/` — the Rust watcher core, C ABI, and USB/Wi-Fi transport implementations
- `config/` — environment configuration files and setup/test helper scripts
- `run_app.ps1` — Windows launcher for the app in debug or production mode
- `run_app.sh` — Linux launcher for the app in debug or production mode
- `LICENSE` — project license

## Technology stack

- Dart / Flutter SDK
- Material Design UI components
- JSON-driven environment configuration via `--dart-define-from-file`
- PowerShell and Bash startup scripts for local execution
- Rust watcher with UDP, ADB-tunnel TCP, and optional libusb transports
- Dart FFI bridge to the Rust Wi-Fi and ADB-tunnel transports on Windows and Android

## Application overview

The main application entry is in `screen_mirror/lib/main.dart`. It creates a `WatcherTerminalApp` with a dark-themed dashboard named "AV Watcher Control Terminal". The dashboard includes:

- status cards for operation mode, communication channel, and stream status
- action buttons to start or stop transmitting or receiving
- a live event console reporting frame transport activity
- peer selection and opt-in LAN discovery
- an optional debug inspector panel for on-demand screen capture and host-side ADB device listing

The app uses compile-time environment variables loaded from JSON config files:

- `OPERATION_MODE`
- `ENABLE_DEBUG_LOGS`
- `SHOW_DEBUG_PANEL`
- `ENVIRONMENT`

These values are defined in the configuration profiles under `config/` and passed into the Flutter app at runtime.

## Rust backend

The Rust library in `rust_backend/` is connected to Flutter through a small C ABI and Dart FFI wrapper. It provides mode-checked watcher operations, UDP frame fragmentation/reassembly with sequence tracking and a bounded jitter buffer, TCP framing over ADB forward/reverse tunnels, and an optional libusb bulk transport. Windows builds compile and bundle the Rust DLL from the Flutter Windows CMake build. Android builds compile armeabi-v7a, arm64-v8a, and x86_64 Rust libraries against the installed NDK before Flutter packages the APK.

Run the backend tests with:

```powershell
cd rust_backend
cargo test
```

Enable the hardware USB implementation with `cargo test --features usb` (and `cargo build --features usb` for builds). USB requires the peer device to use the configured interface/endpoints and the backend's 4-byte big-endian frame-length prefix. The UDP transport takes encoded frame bytes from its caller; it does not capture or encode video.

### Current Wi-Fi workflow

1. Launch the app on both devices while they are on the same local network.
2. Press **Discover** on both devices and select the other device from the **Wi-Fi peer** list.
3. On the receiving device, press **Start Receiving**.
4. On the sending device, press **Start Transmitting**. Android asks for screen-capture consent once when the session starts.
5. The sender continuously captures and transmits JPEG frames (approximately four frames per second on desktop; Android is limited by capture rate). The receiver displays the latest frame.

Both apps must be discoverable and connected to the same LAN; allow the app through host firewalls if prompted. Discovery advertises a TCP presence port and the Rust UDP socket binds to that same local port. Peer addresses currently use IPv4.

### Current USB-tunnel workflow

Connect an Android phone to the desktop over USB, enable ADB debugging, and run peer discovery on the desktop. The desktop applies `adb forward` and `adb reverse` rules for the attached phone; on Android, select **USB Host (ADB tunnel)** and start transmit or receive. The two directions use distinct ADB client ports so their local listeners do not conflict. This is an ADB-backed TCP tunnel, not the standalone libusb bulk transport.

### Device identity and transport clustering

Each MLRC installation creates a persistent random `node_id`. Wi-Fi mDNS and the ADB/USB presence endpoint advertise this ID, and Bluetooth exchanges it through the first RFCOMM identity frame. Verified endpoint-to-node bindings are persisted, so transport entries cluster immediately on later discovery. Transiently lost mDNS entries remain in the same device group as unavailable, but are excluded from automatic handover candidates. Pairing MAC addresses, IP addresses, and ADB serials remain transport endpoints; they are never treated as device identity.

Automatic fallback policy candidates are restricted to currently available channels with the same verified `node_id`. Either endpoint can initiate recovery: the transmitter reacts to worker failure or policy degradation, while the receiver reacts to sustained silence and asks the transmitter to coordinate a cutover. During migration, the sender switches the receiver through its identity-verified presence endpoint, waits for readiness, and only then moves the transmitter. If transmitter startup fails, the sender requests receiver rollback to the previous transport.

### Current Bluetooth workflow

Pair the phone and desktop once in the operating-system Bluetooth settings. Peer discovery lists paired devices through Windows Plug and Play and Android `BluetoothAdapter.getBondedDevices`; an active RFCOMM/profile connection is not required for discovery. On Android, allow the `BLUETOOTH_CONNECT` prompt the first time discovery runs. Select the phone in the desktop app or the desktop in the Android app, start the receiver on one side, and then start the transmitter on the other.

The phone hosts the MLRC SPP RFCOMM server and the desktop connects as the client. The paired devices must still be powered on and within range; pairing is required, but an active Bluetooth connection before starting MLRC is not.

The Bluetooth bridge exchanges periodic peer-identity heartbeats. A stale RFCOMM/local-relay socket is invalidated and reconnected without ending the session; Android teardown waits for relay and pump threads to release their sockets before another Bluetooth session can start. Coordinated USB-to-Bluetooth migration pre-arms Android's SPP server before the Windows receiver connects.

The stream uses H.264 when OpenH264 is available and otherwise falls back to independent JPEG frames. H.265, audio, encryption, and peer authentication are not implemented. Wi-Fi UDP frame packets are acknowledged and retried; the ADB and Bluetooth paths use ordered reliable streams. All paths remain unencrypted and should only be used on trusted links.

The project launchers build the required native Rust library automatically. The Windows CMake build compiles the DLL. For Android, the launcher uses `config/build/build_android_rust.ps1` on Windows or `config/build/build_android_rust.sh` on Linux. These scripts use the Flutter-selected NDK, install any missing Rust targets, and package the armeabi-v7a, arm64-v8a, and x86_64 Rust libraries plus the matching NDK `libc++_shared.so` for Android API 23 under `screen_mirror/android/app/src/main/jniLibs/`. Direct Flutter Android commands bypass this preparation step; use `run_app.ps1` / `run_app.sh` or run the platform build script first.

## Configuration profiles

The project ships with two profile files:

- `config/config_debug.json` — debug mode with logs and debug panel enabled
- `config/config_production.json` — production mode with logs and panel disabled

Example debug profile:

```json
{
  "OPERATION_MODE": "Standby",
  "ENABLE_DEBUG_LOGS": true,
  "SHOW_DEBUG_PANEL": true,
  "ENVIRONMENT": "debug"
}
```

The runtime startup scripts load the selected config and invoke Flutter with `--dart-define-from-file`.

## Setup, build, and run

### Render the architecture diagram

With Node.js and npm available, run this from the repository root:

```powershell
node .\architecture\render_plantuml.mjs
```

The script starts the same `npx -y @plantuml/mcp-js` server configured in `.mcp.json`, calls its `render_diagram` tool, and writes `architecture/ARCHITECTURE.svg`. Optional arguments specify a different input and output:

```powershell
node .\architecture\render_plantuml.mjs .\architecture\ARCHITECTURE.puml .\architecture\output.svg
```

The launchers are the one-stop developer entrypoints. They check for Flutter and Rust, run the matching setup scripts if either is missing, select an environment profile, and build or run for a supported target. The Flutter SDK installed by the setup script is kept in `config/flutter/`.

### Windows host

Run these commands from the repository root in PowerShell:

```powershell
.\run_app.ps1 debug                 # Run on Windows desktop
.\run_app.ps1 prod windows build    # Build a production Windows desktop app
.\run_app.ps1 debug android         # Run on a connected Android device/emulator
.\run_app.ps1 prod android build    # Build a production APK
```

### Linux host

Run these commands from the repository root:

```bash
./run_app.sh debug                  # Run on Linux desktop
./run_app.sh prod linux build      # Build a production Linux desktop app
./run_app.sh debug android         # Run on a connected Android device/emulator
./run_app.sh prod android build    # Build a production APK
```

The command format is:

```text
run_app [debug|prod] [host|windows|linux|android] [run|build]
```

### Create Windows and Android builds

From the repository root, run the Windows commands in PowerShell on a Windows host. The launcher selects the production profile and builds each target in release mode:

```powershell
.\run_app.ps1 prod windows build
.\run_app.ps1 prod android build
```

The Windows app is written under `screen_mirror\build\windows\`; the Android APK is written under `screen_mirror\build\app\outputs\flutter-apk\`. Android builds do not require a connected device. Windows desktop builds must run on Windows and require Visual Studio 2022 with the **Desktop development with C++** workload and C++ ATL. The launcher checks and installs required tooling where possible; see [What setup automates](#what-setup-automates) for details.

On Linux, build the Android APK with:

```bash
./run_app.sh prod android build
```

The generated APK currently uses Flutter's debug signing configuration, so it is not ready for store distribution.

If a build reports missing Dart files under the Pub cache (for example `jni.dart` or `desktop_screenshot.dart`), first restore network access to `pub.dev` and `storage.googleapis.com`, then repair the cache and dependencies:

```powershell
Push-Location .\screen_mirror
& "$env:LOCALAPPDATA\mlrc-accs\flutter\bin\flutter.bat" pub cache repair
& "$env:LOCALAPPDATA\mlrc-accs\flutter\bin\flutter.bat" pub get
Pop-Location
```

The launch scripts resolve Flutter packages before building so incomplete dependencies fail before the native compiler runs.

Show launcher-specific usage and examples with `.\run_app.ps1 -Help` in PowerShell or `./run_app.sh --help` in Bash. Help exits before checking or installing any tools.

Target defaults to `host` and action defaults to `run`. Windows desktop builds must run on Windows; Linux desktop builds must run on Linux. Android run requires exactly one authorized Android device or running emulator; the launcher checks ADB and explicitly targets that device instead of offering desktop or web targets. Unlock a USB-connected device and accept its USB debugging prompt, or start an emulator in Android Studio Device Manager first. Android builds do not require a connected device and produce an APK under `screen_mirror/build/app/outputs/flutter-apk/`. Production APKs currently use Flutter's debug signing configuration and are not ready for store distribution.

### What setup automates

- On Windows, Flutter stable is installed under `%LOCALAPPDATA%\mlrc-accs\flutter\` outside the repository sandbox. An existing `config\flutter\` checkout is migrated automatically.
- The Flutter setup enables Git long-path support for checkout and updates. If setup detects an incomplete checkout, remove `%LOCALAPPDATA%\mlrc-accs\flutter\` and rerun the setup or launcher.
- Rust is installed if missing, using the platform scripts in `config/setup/`.
- Android SDK Platform-Tools (ADB) are checked for Windows and Linux desktop runs and Android targets. If ADB is unavailable, the launcher downloads the official Platform-Tools into `config/adb/` and adds them to the current process's `PATH`.
- Android builds check the NDK version required by the selected Flutter SDK and install it through the Android CLI or `sdkmanager` if it is missing.
- Linux desktop dependencies are installed through `apt` when missing. This requires an apt-based distribution and `sudo`.
- For Windows desktop builds, Visual Studio 2022 with the **Desktop development with C++** workload and C++ ATL is required. The launcher installs Visual Studio Build Tools with `winget` if Visual Studio is absent, or adds the missing components to an existing Visual Studio installation.
- Windows desktop builds also require symbolic-link creation. The launcher checks this before setup; if the check fails, enable Developer Mode in Settings (`start ms-settings:developers`) or run PowerShell as an administrator, then rerun.
- For Android, Windows automatically installs Android Studio with `winget` if the Android SDK is absent. On Linux, Android Studio is installed with `snap` when available. In either case, open Android Studio once, finish its setup wizard, install the Android SDK, Platform-Tools, and Command-line Tools (latest), then rerun the launcher. Android SDK licenses are presented for acceptance by the launcher.

Tool installation requires network access. Some setup steps require administrator privileges or `sudo`. Android devices need USB debugging enabled and authorization on the device; emulators must be started before running the Android target.

The setup helpers can also be run directly:

- `config/setup/setup_flutter.ps1` / `config/setup/setup_flutter.sh`
- `config/setup/setup_rust.ps1` / `config/setup/setup_rust.sh`
- `config/setup/setup_adb.ps1` / `config/setup/setup_adb.sh`
- `config/setup/setup_ndk.ps1` / `config/setup/setup_ndk.sh`
- `config/build/build_android_rust.ps1` / `config/build/build_android_rust.sh` build and package the Android Rust libraries (the Android launchers run these automatically).

The `config/test/test_rust.ps1` and `config/test/test_rust.sh` scripts compile and run a small Rust verification program in four parallel instances.

## Debug panel features and limits

The debug panel uses real OS capture and device discovery APIs:

- **Screen capture:** click **Capture** to request a single current-screen preview. Windows and Linux use the desktop screenshot API. Android invokes the OS screen-capture consent flow, briefly records to the app-private cache, extracts one frame, and deletes the temporary recording. The preview is kept in app memory only and is discarded when replaced or when the app exits. While transmitting, each captured frame is sent to the selected peer. Android requires the user to approve the system prompt for each capture session; audio capture is not enabled.
- **Wi-Fi discovery:** click **Discover** to advertise this app and discover other MLRC instances on the same LAN using mDNS service type `_mlrc-accs._tcp`. Discovery is opt-in and limited to peers advertising that service; it does not sweep the subnet or identify arbitrary devices. The app advertises a small TCP presence endpoint that returns `MLRC-ACCS/1`; Rust uses UDP for frame transport on the same port number.
- **USB discovery:** on Windows and Linux hosts, **Discover** runs `adb devices -l` and shows ADB-reported devices, including their authorization state. The desktop launchers set up Platform-Tools if needed. Connect the device, enable USB debugging, and authorize the host on the device. An Android app cannot run host-side ADB to enumerate its own USB connection.
- **Bluetooth discovery:** **Discover** lists already-paired devices even when their RFCOMM connection is inactive. Android may request `BLUETOOTH_CONNECT`; Windows uses its paired Bluetooth device inventory. Unpaired-device radio inquiry is not implemented. Paired audio/headset devices are shown with Bluetooth labels but do not provide the MLRC SPP service; select the phone/desktop MLRC endpoint, not a headset.

Discovery requires devices to be on the same network with multicast/mDNS allowed. For Android, local network access is declared in the manifest. The same application must be running with discovery active on another device for that device to appear. After selecting a peer, start **Receive** on one device and **Transmit** on the other to open the Rust transport.

Android screen capture support raises the app's minimum Android SDK level to API 23 (Android 6.0).

The Android Gradle scripts for `flutter_screen_recording` and `video_thumbnail` are maintained as local copies under `screen_mirror/packages/` because their published scripts use obsolete repositories and Gradle APIs. Their upstream MIT license files are retained alongside the source.

## Important implementation note

The Flutter app uses the Rust transport over FFI on Windows and Android. H.264 video encoding and decoding, continuous capture, Wi-Fi UDP, ADB-backed USB TCP, and Windows/Android RFCOMM are implemented. The session transport is selected explicitly by the user; automatic cross-transport handover is disabled until candidates can be tied to the same physical peer and measured rather than inferred from unrelated paired devices. Audio, end-to-end encryption, peer authentication, production device pairing, and the standalone native USB bulk workflow remain incomplete.

## Testing status

The project includes a starter widget test in `screen_mirror/test/widget_test.dart`, but it is a generic Flutter template and does not reflect the actual app behavior. It should be replaced or reworked if the project is expanded into a real application with testable UI behavior.

## Summary

`MLRC ACCS` is a Flutter prototype for multi-transport screen sharing with a Rust transport backend. It combines a dark terminal dashboard, configuration profiles, peer discovery, H.264/JPEG capture, Wi-Fi, ADB-tunnel USB, and paired Bluetooth RFCOMM.
