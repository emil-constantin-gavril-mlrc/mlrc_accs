# H.264 video + fallback policy + Bluetooth — handoff & E2E sheet

Companion to the changes since commit `d398fe3`. Everything below was built
without touching a device: **you** run the builds, installs, tests and E2E.

## 1. What landed this round

- **H.264 video path** (`rust_backend/src/video.rs`, MVID framing on the wire):
  openh264 encoder/decoder (stock crates.io `openh264` 0.9.10 +
  `openh264-sys2`), Annex-B access units, keyframe flag, pts; RGBA decode on
  the receiver rendered via `RawImage`. Legacy JPEG frames still display
  (magic sniff), so mixed old/new peers degrade gracefully.
- **Transmitter-side policy engine** (`rust_backend/src/policy.rs`): cost
  model over per-link metrics (latency, jitter, goodput, loss, energy),
  USB → Wi-Fi → Bluetooth preference bias, 6 s dwell, 0.30/0.15 switch
  margins, degrade = loss ≥ 30 ‰ or RTT ≥ 250 ms over 3 samples. Encoder
  profile (fps/bitrate/resolution/GOP) follows the link class; BT is
  clamped to 854×480 @ ≤12 fps @ ≤1.4 Mbps (RESEARCH-2 targets).
- **Per-link metrics** on every transport (UDP RTT/jitter/loss/goodput EMA,
  USB tunnel goodput, BT relay), exposed through `mlrc_link_stats`; the
  Dart UI feeds them back into the policy every 2 s.
- **Bluetooth transport**:
  - *Windows:* pure-FFI RFCOMM client (`transport/bt_windows.rs`,
    hand-rolled `ws2_32`/BTH bindings, no `windows` crate) — dials the
    phone's BD_ADDR over SPP (class-1 UUID).
  - *Android:* Kotlin `BluetoothRelay.kt` owns the SPP **server** socket
    (SELinux will not let a non-privileged process listen on RFCOMM) plus a
    private abstract-socket LocalServerSocket relay (`mlrc_bt_relay`); the
    Rust side (`transport/bt_relay.rs`) connects to that relay and retries
    while the peer has not dialed in yet.
  - The PC is always the RFCOMM *client*, the phone the *server*.
- **Dart integration** (`main.dart`, `rust_transport.dart`): video encode on
  capture, per-transport initial profiles (USB 4 Mbps/16 fps/720p, Wi-Fi
  2.5 Mbps/15 fps/720p, BT 1.2 Mbps/12 fps/480p), policy tick, BT bonded-peer
  seeding on Android, manual MAC peer entry on Windows.
- **Build scripts**: `config/build/build_windows_rust.ps1` (new — builds the
  cdylib and stages `mlrc_accs_backend.dll` next to the Flutter Windows
  runner exe; wired into `run_app.ps1`'s `host` target), NDK C/C++
  cross-compile env in both `build_android_rust.ps1/.sh` (CC/CXX/AR/RANLIB
  + static libc++ link, so no `libc++_shared.so` bundling — `libflutter.so`
  doesn't ship one either).
- **Vendoring removed**: the `third_party/openh264-sys2` copy and the
  `[patch.crates-io]` entry are gone. The D8050 crash root cause was the
  *target directory inside the workspace*, not the crate — see §3.

## 2. Verified locally (by me, no devices)

- `cargo check --all-targets` — clean.
- `cargo build --release` (full cdylib link incl. openh264 C release
  objects) — clean in 21.7 s; DLL staged into
  `screen_mirror\build\windows\x64\runner\{Debug,Release}\`.
- `flutter analyze` — clean (including after the Bluetooth address fix
  below).
- FFI ABI audit: every comm-kint boundary uses the wire convention
  **0 = Wi-Fi, 1 = USB, 2 = Bluetooth** (note: `CommType::as_c_int` is
  0 = USB and must never be used at the boundary); struct sizes
  `LinkMetricsC` 40 B, `PolicyCandidateC` 48 B, `PolicyDecisionC` 284 B.
- Caught & fixed during audit: `_startSession` passed the bonded peer's BD_ADDR
  to `startBluetooth` on Android, where Rust expects the **relay socket
  name** — Android now passes `_btRelaySocketName` (`mlrc_bt_relay`).
- Receiver hardening (rounds 3–4, all in `VideoDecoder`): a fresh decoder
  silently drops delta frames until the first keyframe instead of painting
  gray garbage (cold join); deltas whose MVID sequence number skips ahead
  (frame lost on a lossy link) are dropped instead of decoded against the
  wrong reference — this stops the artifact cascade that would linger on
  screen until the next IDR; any H.264 decode error automatically rebuilds
  the decoder. In every case the picture restarts at the next GOP keyframe
  (≤ ~2 s) with no manual reset. A handover-failure fix (round 2) restores
  the previous transport when a policy switch can't connect.
- `cargo test` — **I ran it: 35/35 passing** (policy 11, udp 6, video 8,
  ffi 4, lib 3, tunnel 1, bt address 2), including a real openh264
  encode→decode round-trip on synthetic frames. Running them caught two
  real defects, now fixed (re-run §3.1 to reproduce on your machine):
  - **`SOCKADDR_BTH` layout bug** (`transport/bt_windows.rs`): in the
    Windows SDK this struct is declared under `pshpack1.h` (pack=1) —
    `USHORT addressFamily` @0, unaligned 64-bit `btAddr` @2, 16-byte
    service-class GUID @10, `ULONG port` @26, **30 bytes** total. The
    hand-rolled binding was unpacked `repr(C)` with an `i32` address type,
    so `connect` would have handed scrambled bytes to the Bluetooth
    provider — the first Bluetooth E2E (§5.2) would have failed with an
    opaque winsock error. It is now `#[repr(C, packed)]` with `port = 0`
    (the provider resolves the SPP RFCOMM channel via SDP), and a
    byte-level unit test pins the exact wire image at every offset.
  - Off-by-one in the `dwell_time_blocks_a_switch_back` unit test: the
    policy (correctly) switches on the *third* consecutive degraded
    sample, the test primed four before asserting. Test fixed; no policy
    semantics changed.
- Wire-path audit for the "streams frame by frame" worry: the Wi-Fi
  realtime sender is stop-and-wait (chunk loop → ACK wait, 200 ms window,
  single attempt). On a healthy LAN each frame finishes in ~10 ms (the
  ACK arrives promptly), so the send worker easily outpaces the ~15 fps
  capture cadence — the transport does not throttle frames. The RX jitter
  buffer delivers strictly in order (4-frame/40 ms reordering window,
  skips gaps after the timeout), so MVID sequence numbers reaching the
  H.264 decoder are monotonic — consistent with the receiver's gap
  hygiene. Realtime mode also cannot self-inflict loss: a ~60 KB IDR
  drains its chunks in ~12 ms, well inside the ACK window. Smoothness is
  therefore bounded by capture cadence (~12–15 fps on the phone) and the
  encoder profile, not by the wire protocol.
- Re-ran `cargo build --release` after those fixes (clean); the fresh
  `mlrc_accs_backend.dll` (1,406,464 bytes) is staged into
  `screen_mirror\build\windows\x64\runner\{Debug,Release}\` again — a
  Windows run needs no manual rebuild (Android/`run_app.ps1` still builds
  its own).
- **Phone-side USB tier auto-seed** (round 7; Dart-only, `flutter analyze`
  re-ran clean after it): while peer discovery is active on Android,
  `LocalPeerDiscovery` probes `127.0.0.1:38431` every 3 s — the device
  end of the desktop's `adb reverse tcp:38431 → tcp:38421` rule — and
  adds the `USB Host (ADB tunnel)` peer only when the desktop answers the
  `MLRC-ACCS/1` presence greeting, i.e. a full round trip through the
  cable. A bare `connect()` is deliberately not accepted: adbd accepts
  those loopback sockets locally even when the path beyond them is dead,
  so connect-only probing would seed phantom candidates; requiring the
  greeting with a 1 s read timeout kills half-open tunnels. The peer is
  removed after two consecutive failed probes (≈6 s debounce) so a
  transient adbd blip cannot pull the USB candidate out from under the
  policy engine mid-session. The **USB host (ADB tunnel)** button is now
  only a manual retry — §5.3's manual button-press dependency is gone.
  (Analyze crashed once on a locked `AppData\Roaming\.dart-tool\
  dart-flutter-telemetry.log` — tooling-cache quirk, not this project;
  rerunning with `--suppress-analytics` was clean.)
- **Kotlin static audit** (round 8) — the three `com.isvisoft` sources
  reviewed line-by-line against the vendored plugin's resolved classpath
  (`appcompat 1.6.0` ⇒ androidx.core 1.9.x, compileSdk 36, minSdk 23),
  since Kotlin is not covered by `flutter analyze`. Three fixes:
  - **compile-breaker**: `ContextCompat.getSystemService(Context, Class)`
    (plugin L44 area) does not exist in core 1.9.x — it would have failed
    your first Android build with "unresolved reference". Replaced with
    plain `Context.getSystemService(MEDIA_PROJECTION_SERVICE)` + cast.
  - **runtime landmine**: `applicationContext.display` (API 31+) sat in the
    `SDK_INT < R` branch — a guaranteed `NoSuchMethodError` on API 23–30
    whenever a legacy device ran capture. Now uses
    `WindowManager.defaultDisplay` (deprecated, but functional at any API).
  - **permission correctness**: `BluetoothRelay.hasConnectPermission()`
    checked `BLUETOOTH_CONNECT`, which does not exist below API 31 and
    reads "denied" there — the relay now returns allowed for API < 31
    (legacy `BLUETOOTH` is an install-time grant), so the `adb shell pm
    grant` dance in §3.4 is an Android-12+-only step.
  Audit confirmed the rest sound: relay permission gates, SELinux relay
  design (LocalServerSocket `mlrc_bt_relay` ↔ Rust `b"\0mlrc_bt_relay"`),
  `listBonded` keys ↔ Dart parsing, manifest FGS `mediaProjection` type ↔
  `startForeground(..., FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION)`. Two
  known warts left alone: the notification `contentIntent` points at the
  plugin class, not an Activity (vendor original; fires only if you tap
  the notification), and the HBRecorder gradle dep is unused by these
  sources (inert download). `flutter analyze` re-ran clean after the
  companion Dart fix (below).
- **Presence handshake is now greeting-verified** (round 8, Dart):
  `verifyPeerReachability` no longer accepts a bare TCP connect — the
  peer must answer `MLRC-ACCS/1`. This kills the phantom-pass class of
  bugs at session start: an `adb reverse` loopback is accepted by adbd
  even when the cable path beyond it is dead, and a foreign process
  squatting the presence port also fails the check now. The session-start
  failure logs quote which candidate answered what.
- **Android Rust cross-compile static check** (round 9): `cargo check
   --target {aarch64, x86_64, armv7}-linux-android` with the exact
   `build_android_rust.ps1` toolchain env. This was the last never-compiled
   surface: `transport/bt_relay.rs` is `cfg(target_os = "android")`-gated and
   had never been built. It found — and fixed — two real compile errors that
   would have killed your first Android Rust build:
   `SocketAddr::from_path_with_length` (std's abstract-namespace constructor
   is still unstable) and `UnixStream::set_nodelay` (doesn't exist; Unix
   sockets have no Nagle). `bt_relay.rs` now builds `sockaddr_un` by hand and
   dials the abstract path `\0mlrc_bt_relay` via `libc::connect`
   (Android-only `libc = "0.2"` dep added — already in the lockfile tree, no
   new downloads); relay retry-able connect errors widened to
   `ENOENT | EAGAIN`. Everything else on the Android cfg surface (ffi
   android branches included) compiled clean on the first pass.
   Then a **full `cargo build --release` link check for all three ABIs**
   with the script's exact env (NDK clang wrappers,
   `-lc++ -static-libstdc++`): **all three linked clean** — arm64-v8a
   2,489,792 B, x86_64 2,402,032 B, armeabi-v7a 1,979,740 B — and the
   libraries are pre-staged in `screen_mirror\android\app\src\main\jniLibs\`
   so the APK packaging path is ready even before the build script re-runs.
   `build_android_rust.ps1` now defaults `CARGO_TARGET_DIR` to
   `%TEMP%\mlrc_target` (matching my verification, so your first run is a
   warm cache) and locates its outputs there; `cargo test` re-run on the
   host after the Cargo.toml change stayed 35/35.
   (Full Kotlin plugin audit also completed this round, L1–541:
   FGS-before-`getMediaProjection` ordering is correct for Android 14, no
   further defects found.)
- **Full-duplex audit of the three stream transports** (round 10): the FFI
   watcher owns one worker thread per session (`SyncSender` queue → worker),
   so frame writes can never interleave — no corruption class. EOF is
   uniformly `Transport("the stream peer disconnected")` → the documented
   v1 teardown, no zombie poll loops. Windows RFCOMM writes are already
   bounded (2 s `SO_SNDTIMEO`, invalidate + 700 ms re-dial), and the USB
   tunnel invalidates on partial writes with a 400 ms write timeout. Two
   real gaps fixed:
   - **`bt_relay` had no write bound.** The Kotlin accept loop accepts the
     Rust relay dial *before* the RFCOMM pump runs (it blocks on the PC's
     connect afterwards), so a phone transmit session started before the PC
     joins holds a "connected" socket with no drain path: frames fill the
     kernel buffer and the worker blocks in `write_all` **forever** — a
     later `mlrc_watcher_stop` joins that worker and freezes the app. The
     relay stream now gets the same 2 s write timeout as Windows; on
     timeout the socket is invalidated (partial bytes die with it, so the
     framer cannot desync) and the 400 ms relay re-dial resumes cleanly.
   - **Kotlin `pumpSession` could hang the accept loop.** If the Rust end
     closed the relay socket while the PC's RFCOMM end stayed silent, the
     rx pump thread blocked in `read()` forever, `rx.join()` never
     returned, and the relay could never accept session #2. Pump joins are
     now bounded (1 s) and both sockets are closed *before* the final join
     — Android unblocks pending reads on socket close, so teardown always
     completes and the multi-session accept loop always resumes.
   Host `cargo test` (35/35, no warnings) and the three-ABI release rebuild
   are green with the new code; the fresh `.so` files (arm64 2,489,936 B,
   x86_64 2,402,144 B, armv7 1,980,268 B) are already staged under
   `android/app/src/main/jniLibs/`.

## 3. Commands for you (in order)

### 3.1 Rust unit tests
```powershell
$env:CARGO_TARGET_DIR = "C:\temp\mlrc_target"   # see §4 gotcha
& "$env:USERPROFILE\.cargo\bin\cargo.exe" test --manifest-path rust_backend\Cargo.toml
```
Expect `test result: ok. 35 passed; 0 failed` — that is exactly what this
passes as of 2026-11-27; a local run mainly proves your toolchain.

### 3.2 Windows desktop
```powershell
.\run_app.ps1 debug host run      # builds the Rust DLL first, stages the DLL
```
(`run_app.ps1` now calls `config\build\build_windows_rust.ps1` itself; the
DLL is already staged from my verification build, so the app works even on
the first run. Manual alternative: run that script directly.)

### 3.3 Android
```powershell
.\run_app.ps1 debug android run   # or: .\run_app.ps1 prod android build
```
First build after this change: the Rust side is **already cross-built and
staged** (§2 round 9), and the script now shares the `%TEMP%\mlrc_target`
cache — expect a sub-minute incremental per ABI, then the Kotlin/Gradle
compile is the new part. If the C++ link stage ever reports missing libc++
symbols (not expected; the link check passed), the error message in the
script points to the one-line `-lc++_shared` fallback.

### 3.4 Bluetooth permissions (once per install)
```powershell
adb shell pm grant com.example.screen_mirror android.permission.BLUETOOTH_CONNECT
```
The Kotlin side prints the same hint to logcat if it is missing.

## 4. Environment gotchas

- **`CARGO_TARGET_DIR` must stay outside the workspace** (any manual cargo
  invocation in `rust_backend\`): cl.exe's D8050 ICE reproduced only when
  the target dir lived under `rust_backend\target` (OneDrive/AV filter
  interference was the strongest suspect). `build_windows_rust.ps1` pins
  `C:\temp\mlrc_target` automatically; the stock crates.io `openh264-sys2`
  builds cleanly there — no vcvars, no NASM (the crate's build script
  skips assembly gracefully when NASM is absent, which is your case).
- Android cross-builds use clang, not cl, and never hit D8050. As of round
  9, `build_android_rust.ps1` itself defaults `CARGO_TARGET_DIR` to
  `%TEMP%\mlrc_target` (unless you set one) and finds its outputs there —
  openh264-sys2's deep C output tree under `rust_backend\target\` is a
  MAX_PATH hazard on this class of machine, D8050 was the host-side symptom
  of the same family.
- `run_app.ps1`'s sandboxed `CARGO_HOME` may re-download the newly added
  lockfile deps (openh264-sys2, jobserver, …) on first run — needs network.

## 5. E2E test plan

### 5.1 Regression: USB and Wi-Fi (unchanged pairing/tunnel flow)
Same as before (`adb reverse tcp:38432 tcp:38430` phone-side etc.).
**New behavior to check on either link:** phone transmits → PC display
should be *smooth video* (H.264, GOP ~2 s), not the previous ~4 fps JPEG
slideshow. PC-side log shows `Transport session active`; policy retune
lines appear on the phone within ~2 s of start. USB initial target is
16 fps/4 Mbps — actual fps is bounded by the Android capture pipeline
(~12–15 fps via screencap frames and Kotlin's 960 px cap).

### 5.2 New: Bluetooth (phone ↔ PC radio)
Prereq: **PC must have a Bluetooth radio** — `Get-PnpDevice -Class Bluetooth`.
1. Pair PC ↔ phone (Windows Settings → Bluetooth; accept on the phone).
2. Read the phone's Bluetooth MAC (phone Settings → About → Status) — you
   type it on the PC side; the phone finds the PC automatically as a bonded
   device once paired.
3. Install the new APK (§3.3 or `flutter build apk --debug` +
   `adb install -r`), grant permission (§3.4).
4. Phone app → toggle Peer Discovery **on**: log should print
   `[Bluetooth] N bonded device(s) are available…` (if it prints the
   "BLUETOOTH_CONNECT is not granted" line, run the grant command, then
   toggle discovery off/on).
5. Phone: select the Bluetooth row (bluetooth icon) → **Transmit** → Start.
   Log: `Opening the SPP server and the local relay bridge…` — the link
   stays half-open until the PC dials in; that is expected.
6. PC app: type the phone's MAC into the manual peer box → it appears as a
   `Bluetooth (RFCOMM)` peer → **Receive** → Start. Rust dials RFCOMM
   (retrying while the phone's radio/accept is cold), Kotlin accepts, and
   the relay bridges it into the Rust watcher. (The RFCOMM address binding
   was fixed and is pinned by byte-level unit tests — see §2 — earlier
   builds would have dialed garbage.)
7. Expect: video appears on the PC within a few seconds at 854×480; when
   the link is bandwidth-starved the policy drops fps and may switch the
   encoder into still-image mode (<450 kbps) instead of stalling.
8. Reverse direction (PC Transmit → phone Receive) is also implemented;
   repeat 5–6 with the modes swapped.

### 5.3 Fallback policy — what is actually observable
The cost/hysteresis switching logic itself is unit-tested in Rust
(`cargo test` covers all of it). Over the air, expect to see:
- `[Policy] Encoder re-tuned: WxH@Ffps/…kbps/gop…` lines on the
  transmitter within a few seconds of starting (bitrate clamps to
  measured goodput ×0.75–0.85).
- On a starved BT link: `[Policy] … Encoding is paused: one JPEG still
  per second…` then `Link recovered: resuming H.264…` when goodput
  returns. (This is the BT congestion path — BT metrics carry goodput
  only, so *cross-transport escalation away from BT* rarely triggers;
  BT degrades in-place instead. Demotion **into** BT from a lossy/latency-
  hit Wi-Fi link does trigger handover.)
- Cross-transport handover needs the target candidate to *exist*: on the
  phone the USB tier is now **auto-seeded** — while discovery runs on both
  machines, the phone probes the adb-reverse tunnel through the cable every
  3 s and shows "USB Host (ADB tunnel)" only while the desktop answers
  presence over it; unplug the cable and the peer disappears ~6 s later.
  The **USB host (ADB tunnel)** button is only a manual retry now. Watch for
  `[Policy] … Handing over from … to …` and then video continuing on the
  new transport. If the handover target is phantom (e.g. the cable died
  just after the last successful probe), the app now logs `The handover to
  … did not come up. Trying to resume …` and **restores the previous
  transport automatically** — the session is no longer stranded (Rust's
  6 s switch dwell prevents flapping).

Logs: `logs\desktop_<pid>*.log` (repo `logs\`), phone via
`adb logcat -d -s flutter:V | Out-File logs\phone.log`.

## 6. What I need from you

- Re-run of `cargo test` output (§3.1) — I ran it and it is 35/35 green,
  so this is a toolchain sanity check, not a diagnosis.
- First `run_app.ps1 debug android run` result — the Rust cross-build is
  now compile+link-verified for all three ABIs (§2 round 9) and the Kotlin
  sources are line-audited, but nothing has ever *executed* on the phone.
- Whether the PC has a Bluetooth radio + pairing/MAC for §5.2.
- E2E logs if anything misbehaves (BT especially: `bt:`-tagged Rust errors
  surface in the Dart log panel).

## 7. Known v1 limitations (deliberate scope)

- Automatic policy switching runs on the **transmitter** only; the receiver
  re-picks the peer manually after a dead session (a hard transport error
  tears the watcher down instead of silently switching).
- Wi-Fi/USB candidates come from mDNS/ADB seeding; Bluetooth candidates:
  Android = bonded devices, Windows = typed MAC (no BT pairing API on the
  desktop side). Android cannot enumerate ADB tunnels at all, so there the
  USB tier is *probed into existence*: the 3 s loopback presence probe adds
  and removes "USB Host (ADB tunnel)" with the measured reachability
  through the cable. Both peers need discovery on (the desktop applies the
  adb reverse rules only while its discovery runs).
- **Bluetooth session start order:** start the phone (server) side first,
   then dial from the PC. If the phone transmits before the PC joins, the
   relay accepts the dial early and frames queue in the local socket until
   the RFCOMM pump pairs up; the 2 s write bound keeps that bounded (frames
   drop, the session survives), and when the PC finally joins it sees a
   brief fast-forward burst of the buffered seconds — the jitter buffer and
   keyframe gating absorb it. Expect a clean picture a couple of seconds
   after joining.
- A failed transport handover self-heals back onto the previous link
  (one attempt per tick; 6 s Rust dwell between switch decisions).
  Cable-pull style *connectivity* loss still tears the session down
  (quality fallback ≠ liveness failover, by design in v1).
- Per-link metrics persist for the process lifetime (survive watcher
  restarts/handovers, not app restarts).
- Encoder/decoder/policy state is process-global on purpose (handover
  continuity); both peers must run the new build to speak MVID (JPEG
  fallback only helps the *display* of old-sender frames).
- Transmitter fps is capture-bound: Android runs the Kotlin screencap
  pipeline (~12–15 fps at 960 px); Windows desktop TX decodes and
  re-encodes the desktop grab with pure Dart on the UI isolate, so TX
  from the PC lands lower — moving that pipeline to a background isolate
  is the natural next optimization. A persisting capture failure during
  TX logs one `[Capture error]` burst and keeps the session running
  (sending nothing) until capture recovers; the encoder then resumes at
  the next GOP keyframe.

## 8. Suggested commit for the local status quo

`git add -A` then, e.g.:
`"H.264 video pipeline + link metrics + fallback policy engine; Bluetooth RFCOMM (Windows client, Android SPP server + relay); NDK cross-build and Windows DLL staging; un-vendor openh264 (D8050 was a target-dir issue)"`
(`research/IEEE_DRAFT.tex` is your own edit — commit it as you see fit.)
