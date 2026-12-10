import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

// Wire-level communication kinds shared with the Rust policy/transport ABI.
// This encoding intentionally matches the legacy watcher `comm` argument and
// the policy C structs: 0 = Wi-Fi, 1 = USB, 2 = Bluetooth.
const int mlrcCommWifi = 0;
const int mlrcCommUsb = 1;
const int mlrcCommBluetooth = 2;

// Policy candidate availability states (mirror LinkState in policy.rs).
const int mlrcCandidateUnavailable = 0;
const int mlrcCandidatePrior = 1;
const int mlrcCandidateMeasured = 2;

final class LinkMetricsC extends ffi.Struct {
  @ffi.Double()
  external double roundTripMs;

  @ffi.Double()
  external double jitterMs;

  @ffi.Double()
  external double goodputKbps;

  @ffi.Double()
  external double lossPermille;

  @ffi.Double()
  external double ageMs;
}

final class PolicyCandidateC extends ffi.Struct {
  @ffi.Int32()
  external int comm;

  @ffi.Int32()
  external int state;

  external LinkMetricsC metrics;
}

final class PolicyDecisionC extends ffi.Struct {
  @ffi.Int32()
  external int switchComm;

  @ffi.Int32()
  external int stillImage;

  @ffi.Int32()
  external int maxWidth;

  @ffi.Int32()
  external int maxHeight;

  @ffi.Int32()
  external int fps;

  @ffi.Int32()
  external int bitrateKbps;

  @ffi.Int32()
  external int gopFrames;

  @ffi.Array(256)
  external ffi.Array<ffi.Char> reason;
}

typedef _StartNative = ffi.Int32 Function(
  ffi.Uint32,
  ffi.Uint16,
  ffi.Uint32,
  ffi.Uint16,
  ffi.Uint32,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _StartDart = int Function(
  int,
  int,
  int,
  int,
  int,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _StartBluetoothNative = ffi.Int32 Function(
  ffi.Uint32,
  ffi.Pointer<ffi.Char>,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _StartBluetoothDart = int Function(
  int,
  ffi.Pointer<ffi.Char>,
  ffi.Pointer<ffi.Pointer<ffi.Void>>,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _SendNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  ffi.IntPtr,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _SendDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Uint8>,
  int,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _PollNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.IntPtr>,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _PollDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.IntPtr>,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _FreeBufferNative = ffi.Void Function(
  ffi.Pointer<ffi.Uint8>,
  ffi.IntPtr,
);
typedef _FreeBufferDart = void Function(ffi.Pointer<ffi.Uint8>, int);
typedef _AcknowledgedBytesNative = ffi.IntPtr Function(ffi.Pointer<ffi.Void>);
typedef _AcknowledgedBytesDart = int Function(ffi.Pointer<ffi.Void>);
typedef _StopNative = ffi.Void Function(ffi.Pointer<ffi.Void>);
typedef _StopDart = void Function(ffi.Pointer<ffi.Void>);
typedef _SetRealtimeFramesNative = ffi.Void Function(ffi.Int32);
typedef _SetRealtimeFramesDart = void Function(int);
typedef _LinkStatsNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<LinkMetricsC>,
);
typedef _LinkStatsDart = int Function(
  ffi.Pointer<ffi.Void>,
  ffi.Pointer<LinkMetricsC>,
);
typedef _VideoStartEncodeNative = ffi.Int32 Function(
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Int32,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _VideoStartEncodeDart = int Function(
  int,
  int,
  int,
  int,
  int,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _VideoEncodeNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8>,
  ffi.IntPtr,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.IntPtr>,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _VideoEncodeDart = int Function(
  ffi.Pointer<ffi.Uint8>,
  int,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.IntPtr>,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _VideoForceKeyframeNative = ffi.Int32 Function();
typedef _VideoForceKeyframeDart = int Function();
typedef _VideoStartDecodeNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _VideoStartDecodeDart = int Function(ffi.Pointer<ffi.Char>, int);
typedef _VideoResetDecodeNative = ffi.Int32 Function();
typedef _VideoResetDecodeDart = int Function();
typedef _VideoDecodeNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8>,
  ffi.IntPtr,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.IntPtr>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _VideoDecodeDart = int Function(
  ffi.Pointer<ffi.Uint8>,
  int,
  ffi.Pointer<ffi.Pointer<ffi.Uint8>>,
  ffi.Pointer<ffi.IntPtr>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Int32>,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _PolicyEvaluateNative = ffi.Int32 Function(
  ffi.Int32,
  ffi.Pointer<LinkMetricsC>,
  ffi.Pointer<PolicyCandidateC>,
  ffi.Int32,
  ffi.Pointer<PolicyDecisionC>,
  ffi.Pointer<ffi.Char>,
  ffi.IntPtr,
);
typedef _PolicyEvaluateDart = int Function(
  int,
  ffi.Pointer<LinkMetricsC>,
  ffi.Pointer<PolicyCandidateC>,
  int,
  ffi.Pointer<PolicyDecisionC>,
  ffi.Pointer<ffi.Char>,
  int,
);
typedef _PolicyResetNative = ffi.Int32 Function();
typedef _PolicyResetDart = int Function();

/// Plain-Dart snapshot of one link's measured quality window.
class LinkMetricsSnapshot {
  const LinkMetricsSnapshot({
    required this.roundTripMs,
    required this.jitterMs,
    required this.goodputKbps,
    required this.lossPermille,
    required this.ageMs,
  });

  final double roundTripMs;
  final double jitterMs;
  final double goodputKbps;
  final double lossPermille;
  final double ageMs;

  bool get isStale => !ageMs.isFinite || ageMs > 5000;
}

/// A decoded H.264 video frame: RGBA bytes plus geometry metadata.
class VideoFrame {
  const VideoFrame({
    required this.rgba,
    required this.width,
    required this.height,
    required this.ptsMs,
  });

  final Uint8List rgba;
  final int width;
  final int height;
  final int ptsMs;
}

/// Candidate transport entry handed to the fallback policy each tick.
class PolicyCandidate {
  const PolicyCandidate({
    required this.comm,
    required this.state,
    this.metrics,
  });

  final int comm;
  final int state;
  final LinkMetricsSnapshot? metrics;
}

/// One fallback-policy verdict: whether to switch transports and which
/// encoder profile the transmit pipeline should apply.
class PolicyDecision {
  const PolicyDecision({
    required this.switchToComm,
    required this.stillImageMode,
    required this.maxWidth,
    required this.maxHeight,
    required this.fps,
    required this.bitrateKbps,
    required this.gopFrames,
    required this.reason,
  });

  /// Null keeps the current transport; otherwise the wire comm kind to move
  /// to (see the mlrcComm* constants).
  final int? switchToComm;
  final bool stillImageMode;
  final int maxWidth;
  final int maxHeight;
  final int fps;
  final int bitrateKbps;
  final int gopFrames;
  final String reason;
}

class RustTransport {
  RustTransport._(ffi.DynamicLibrary library)
    : _start = library.lookupFunction<_StartNative, _StartDart>(
        'mlrc_watcher_start',
      ),
      _startBluetooth = library.providesSymbol('mlrc_watcher_start_bluetooth')
          ? library.lookupFunction<_StartBluetoothNative, _StartBluetoothDart>(
              'mlrc_watcher_start_bluetooth',
            )
          : null,
      _send = library.lookupFunction<_SendNative, _SendDart>(
        'mlrc_watcher_send',
      ),
      _poll = library.lookupFunction<_PollNative, _PollDart>(
        'mlrc_watcher_poll',
      ),
      _freeBuffer = library.lookupFunction<_FreeBufferNative, _FreeBufferDart>(
        'mlrc_buffer_free',
      ),
      _acknowledgedBytes = library
          .lookupFunction<_AcknowledgedBytesNative, _AcknowledgedBytesDart>(
            'mlrc_watcher_acknowledged_bytes',
          ),
      _stop = library.lookupFunction<_StopNative, _StopDart>(
        'mlrc_watcher_stop',
      ),
      _setRealtimeFrames = library
          .lookupFunction<_SetRealtimeFramesNative, _SetRealtimeFramesDart>(
            'mlrc_set_realtime_frames',
          ),
      _linkStats = library.lookupFunction<_LinkStatsNative, _LinkStatsDart>(
        'mlrc_watcher_link_stats',
      ),
      _videoStartEncode = library
          .lookupFunction<_VideoStartEncodeNative, _VideoStartEncodeDart>(
            'mlrc_video_start_encode',
          ),
      _videoEncode = library
          .lookupFunction<_VideoEncodeNative, _VideoEncodeDart>(
            'mlrc_video_encode',
          ),
      _videoApplyProfile = library
          .lookupFunction<_VideoStartEncodeNative, _VideoStartEncodeDart>(
            'mlrc_video_apply_profile',
          ),
      _videoForceKeyframe = library
          .lookupFunction<_VideoForceKeyframeNative, _VideoForceKeyframeDart>(
            'mlrc_video_force_keyframe',
          ),
      _videoStopEncode = library
          .lookupFunction<_PolicyResetNative, _PolicyResetDart>(
            'mlrc_video_stop_encode',
          ),
      _videoStartDecode = library
          .lookupFunction<_VideoStartDecodeNative, _VideoStartDecodeDart>(
            'mlrc_video_start_decode',
          ),
      _videoResetDecode = library
          .lookupFunction<_VideoResetDecodeNative, _VideoResetDecodeDart>(
            'mlrc_video_reset_decode',
          ),
      _videoDecode = library
          .lookupFunction<_VideoDecodeNative, _VideoDecodeDart>(
            'mlrc_video_decode',
          ),
      _videoStopDecode = library
          .lookupFunction<_PolicyResetNative, _PolicyResetDart>(
            'mlrc_video_stop_decode',
          ),
      _policyEvaluate = library
          .lookupFunction<_PolicyEvaluateNative, _PolicyEvaluateDart>(
            'mlrc_policy_evaluate',
          ),
      _policyReset = library
          .lookupFunction<_PolicyResetNative, _PolicyResetDart>(
            'mlrc_policy_reset',
          );

  static const int _errorCapacity = 1024;
  final _StartDart _start;
  final _StartBluetoothDart? _startBluetooth;
  final _SendDart _send;
  final _PollDart _poll;
  final _FreeBufferDart _freeBuffer;
  final _AcknowledgedBytesDart _acknowledgedBytes;
  final _StopDart _stop;
  final _SetRealtimeFramesDart _setRealtimeFrames;
  final _LinkStatsDart _linkStats;
  final _VideoStartEncodeDart _videoStartEncode;
  final _VideoEncodeDart _videoEncode;
  final _VideoStartEncodeDart _videoApplyProfile;
  final _VideoForceKeyframeDart _videoForceKeyframe;
  final _PolicyResetDart _videoStopEncode;
  final _VideoStartDecodeDart _videoStartDecode;
  final _VideoResetDecodeDart _videoResetDecode;
  final _VideoDecodeDart _videoDecode;
  final _PolicyResetDart _videoStopDecode;
  final _PolicyEvaluateDart _policyEvaluate;
  final _PolicyResetDart _policyReset;
  ffi.Pointer<ffi.Void>? _watcher;

  factory RustTransport() {
    if (Platform.isWindows) {
      return RustTransport._(ffi.DynamicLibrary.open('mlrc_accs_backend.dll'));
    }
    if (Platform.isAndroid) {
      return RustTransport._(
        ffi.DynamicLibrary.open('libmlrc_accs_backend.so'),
      );
    }
    throw UnsupportedError(
      'The Rust transport is currently packaged for Windows and Android only.',
    );
  }

  static void verifyAvailable() {
    RustTransport();
  }

  RustTransport.fromLibraryPath(String path)
    : this._(ffi.DynamicLibrary.open(path));

  void start({
    required bool transmitting,
    required int localPort,
    required String peerAddress,
    required int peerPort,
    bool tunnel = false,
  }) {
    if (_watcher != null) {
      throw StateError('The Rust transport is already running.');
    }
    final address = InternetAddress.tryParse(peerAddress);
    if (address == null || address.type != InternetAddressType.IPv4) {
      throw FormatException(
        'Peer address must be an IPv4 address.',
        peerAddress,
      );
    }
    if (peerPort < 1 || peerPort > 65535) {
      throw RangeError.range(peerPort, 1, 65535, 'peerPort');
    }
    if (localPort < 0 || localPort > 65535) {
      throw RangeError.range(localPort, 0, 65535, 'localPort');
    }

    final output = calloc<ffi.Pointer<ffi.Void>>();
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      final result = _start(
        transmitting ? 0 : 1,
        localPort,
        address.rawAddress.fold<int>(0, (value, octet) => (value << 8) | octet),
        peerPort,
        tunnel ? 1 : 0,
        output,
        error,
        _errorCapacity,
      );
      if (result != 0) {
        throw StateError(_readError(error));
      }
      _watcher = output.value;
    } finally {
      calloc.free(error);
      calloc.free(output);
    }
  }

  /// Starts a Bluetooth RFCOMM session. On Windows [address] is the peer BD
  /// address ("AA:BB:CC:DD:EE:FF"); on Android it is the abstract socket name
  /// of the Kotlin-owned relay (typically "mlrc_bt_relay").
  void startBluetooth({required bool transmitting, required String address}) {
    if (_watcher != null) {
      throw StateError('The Rust transport is already running.');
    }
    if (address.isEmpty) {
      throw FormatException('Bluetooth address must not be empty.');
    }
    final encodedAddress = address.toNativeUtf8();
    final output = calloc<ffi.Pointer<ffi.Void>>();
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      final startBluetooth = _startBluetooth;
      if (startBluetooth == null) {
        throw StateError(
          'Bluetooth support is unavailable in the packaged native backend. '
          'Rebuild the Rust backend for this platform and restart the app.',
        );
      }
      final result = startBluetooth(
        transmitting ? 0 : 1,
        encodedAddress.cast<ffi.Char>(),
        output,
        error,
        _errorCapacity,
      );
      if (result != 0) {
        throw StateError(_readError(error));
      }
      _watcher = output.value;
    } finally {
      calloc.free(encodedAddress);
      calloc.free(error);
      calloc.free(output);
    }
  }

  void sendFrame(Uint8List frame) {
    final watcher = _requireWatcher();
    final data = calloc<ffi.Uint8>(frame.isEmpty ? 1 : frame.length);
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      data.asTypedList(frame.length).setAll(0, frame);
      final result = _send(watcher, data, frame.length, error, _errorCapacity);
      if (result != 0) {
        throw StateError(_readError(error));
      }
    } finally {
      calloc.free(error);
      calloc.free(data);
    }
  }

  Uint8List? pollFrame() {
    final watcher = _requireWatcher();
    final output = calloc<ffi.Pointer<ffi.Uint8>>();
    final length = calloc<ffi.IntPtr>();
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      final result = _poll(watcher, output, length, error, _errorCapacity);
      if (result == 0) return null;
      if (result < 0) {
        throw StateError(_readError(error));
      }
      try {
        return Uint8List.fromList(output.value.asTypedList(length.value));
      } finally {
        _freeBuffer(output.value, length.value);
      }
    } finally {
      calloc.free(error);
      calloc.free(length);
      calloc.free(output);
    }
  }

  int get acknowledgedBytes => _acknowledgedBytes(_requireWatcher());

  /// Current link-quality window of the running watcher, or null when no
  /// watcher is active (never call through _requireWatcher here: the policy
  /// tick must keep working across transport restarts).
  LinkMetricsSnapshot? linkStats() {
    final watcher = _watcher;
    if (watcher == null) return null;
    final stats = calloc<LinkMetricsC>();
    try {
      if (_linkStats(watcher, stats) != 0) return null;
      return LinkMetricsSnapshot(
        roundTripMs: stats.ref.roundTripMs,
        jitterMs: stats.ref.jitterMs,
        goodputKbps: stats.ref.goodputKbps,
        lossPermille: stats.ref.lossPermille,
        ageMs: stats.ref.ageMs,
      );
    } finally {
      calloc.free(stats);
    }
  }

  /// Process-wide: Wi-Fi sessions retry each frame (0) or send once and count
  /// loss (1). Call before starting the watcher that should be realtime.
  void setRealtimeFrames(bool enabled) {
    _setRealtimeFrames(enabled ? 1 : 0);
  }

  // --- video codec (process-wide singletons inside the Rust core) ---------

  void startVideoEncoder({
    required int bitrateKbps,
    required int fps,
    required int gopFrames,
    required int maxWidth,
    required int maxHeight,
  }) {
    _runVideoCall(
      (error, capacity) => _videoStartEncode(
        bitrateKbps,
        fps,
        gopFrames,
        maxWidth,
        maxHeight,
        error,
        capacity,
      ),
    );
  }

  /// Applies a new rate profile to the running encoder; the next emitted
  /// frame is an IDR. Returns false (without throwing) when no encoder is
  /// running so callers can fall back to still-image sending.
  bool applyVideoProfile({
    required int bitrateKbps,
    required int fps,
    required int gopFrames,
    required int maxWidth,
    required int maxHeight,
  }) {
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      final result = _videoApplyProfile(
        bitrateKbps,
        fps,
        gopFrames,
        maxWidth,
        maxHeight,
        error,
        _errorCapacity,
      );
      if (result == 0) return true;
      if (result < 0 && _readError(error).contains('no video encoder')) {
        return false;
      }
      throw StateError(_readError(error));
    } finally {
      calloc.free(error);
    }
  }

  /// Encodes one JPEG capture into a complete MVID video frame. Returns null
  /// when the rate controller skipped the frame (send nothing this tick);
  /// throws when the encoder failed outright so callers can degrade to still
  /// JPEG frames.
  Uint8List? encodeVideoFrame(Uint8List jpeg) {
    if (jpeg.isEmpty) {
      throw ArgumentError.notNull('jpeg');
    }

    final data = calloc<ffi.Uint8>(jpeg.length);
    final output = calloc<ffi.Pointer<ffi.Uint8>>();
    final length = calloc<ffi.IntPtr>();
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      data.asTypedList(jpeg.length).setAll(0, jpeg);
      final result = _videoEncode(
        data,
        jpeg.length,
        output,
        length,
        error,
        _errorCapacity,
      );
      if (result < 0) {
        throw StateError(_readError(error));
      }
      if (result == 0) return null;
      try {
        return Uint8List.fromList(output.value.asTypedList(length.value));
      } finally {
        _freeBuffer(output.value, length.value);
      }
    } finally {
      calloc.free(error);
      calloc.free(length);
      calloc.free(output);
      calloc.free(data);
    }
  }

  Future<Uint8List?> encodeVideoFrameAsync(Uint8List jpeg) {
    return Isolate.run(() => RustTransport().encodeVideoFrame(jpeg));
  }

  void forceVideoKeyframe() {
    if (_videoForceKeyframe() != 0) {
      throw StateError('No video encoder is running.');
    }
  }

  void stopVideoEncoder() {
    _videoStopEncode();
  }

  void startVideoDecoder() {
    _runVideoCall((error, capacity) => _videoStartDecode(error, capacity));
  }

  void resetVideoDecoder() {
    _videoResetDecode();
  }

  /// Decodes one MVID frame; returns null while the decoder is still
  /// buffering (waiting for the next keyframe).
  VideoFrame? decodeVideoFrame(Uint8List frame) {
    if (frame.isEmpty) {
      throw ArgumentError.notNull('frame');
    }
    final data = calloc<ffi.Uint8>(frame.length);
    final output = calloc<ffi.Pointer<ffi.Uint8>>();
    final length = calloc<ffi.IntPtr>();
    final width = calloc<ffi.Int32>();
    final height = calloc<ffi.Int32>();
    final pts = calloc<ffi.Int32>();
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      data.asTypedList(frame.length).setAll(0, frame);
      final result = _videoDecode(
        data,
        frame.length,
        output,
        length,
        width,
        height,
        pts,
        error,
        _errorCapacity,
      );
      if (result < 0) {
        throw StateError(_readError(error));
      }
      if (result == 0) return null;
      try {
        return VideoFrame(
          rgba: Uint8List.fromList(output.value.asTypedList(length.value)),
          width: width.value,
          height: height.value,
          ptsMs: pts.value,
        );
      } finally {
        _freeBuffer(output.value, length.value);
      }
    } finally {
      calloc.free(error);
      calloc.free(pts);
      calloc.free(height);
      calloc.free(width);
      calloc.free(length);
      calloc.free(output);
      calloc.free(data);
    }
  }

  void stopVideoDecoder() {
    _videoStopDecode();
  }

  // --- fallback policy (process-wide singleton inside the Rust core) ------

  PolicyDecision evaluatePolicy({
    required int currentComm,
    LinkMetricsSnapshot? currentMetrics,
    required List<PolicyCandidate> candidates,
  }) {
    final current = currentMetrics == null
        ? ffi.nullptr
        : calloc<LinkMetricsC>();
    if (currentMetrics != null) {
      current.ref.roundTripMs = currentMetrics.roundTripMs;
      current.ref.jitterMs = currentMetrics.jitterMs;
      current.ref.goodputKbps = currentMetrics.goodputKbps;
      current.ref.lossPermille = currentMetrics.lossPermille;
      current.ref.ageMs = currentMetrics.ageMs;
    }
    final candidateArray = candidates.isEmpty
        ? ffi.nullptr
        : calloc<PolicyCandidateC>(candidates.length);
    if (candidates.isNotEmpty) {
      for (var index = 0; index < candidates.length; index++) {
        final candidate = candidates[index];
        final entry = candidateArray + index;
        entry.ref.comm = candidate.comm;
        entry.ref.state = candidate.state;
        final metrics = candidate.metrics;
        entry.ref.metrics.roundTripMs = metrics?.roundTripMs ?? 0.0;
        entry.ref.metrics.jitterMs = metrics?.jitterMs ?? 0.0;
        entry.ref.metrics.goodputKbps = metrics?.goodputKbps ?? 0.0;
        entry.ref.metrics.lossPermille = metrics?.lossPermille ?? 0.0;
        entry.ref.metrics.ageMs = metrics?.ageMs ?? 0.0;
      }
    }
    final decision = calloc<PolicyDecisionC>();
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      final result = _policyEvaluate(
        currentComm,
        current,
        candidateArray,
        candidates.length,
        decision,
        error,
        _errorCapacity,
      );
      if (result != 0) {
        throw StateError(_readError(error));
      }
      // `reason` is a C `char[256]` inline array inside the struct. The
      // analyzer will not let us touch Array fields directly, so read it by
      // pointer arithmetic past the seven i32 fields (7 x 4 = 28 bytes,
      // C layout guaranteed for this struct).
      assert(ffi.sizeOf<PolicyDecisionC>() == 28 + 256);
      final reason = (decision.cast<ffi.Char>() + 7 * ffi.sizeOf<ffi.Int32>())
          .cast<Utf8>()
          .toDartString();
      final switchComm = decision.ref.switchComm;
      return PolicyDecision(
        switchToComm: switchComm < 0 ? null : switchComm,
        stillImageMode: decision.ref.stillImage != 0,
        maxWidth: decision.ref.maxWidth,
        maxHeight: decision.ref.maxHeight,
        fps: decision.ref.fps,
        bitrateKbps: decision.ref.bitrateKbps,
        gopFrames: decision.ref.gopFrames,
        reason: reason,
      );
    } finally {
      calloc.free(error);
      calloc.free(decision);
      if (candidates.isNotEmpty) calloc.free(candidateArray);
      if (currentMetrics != null) calloc.free(current);
    }
  }

  void resetPolicy() {
    _policyReset();
  }

  void stop() {
    final watcher = _watcher;
    if (watcher == null) return;
    _watcher = null;
    _stop(watcher);
  }

  ffi.Pointer<ffi.Void> _requireWatcher() {
    final watcher = _watcher;
    if (watcher == null) {
      throw StateError('The Rust transport is not running.');
    }
    return watcher;
  }

  void _runVideoCall(
    int Function(ffi.Pointer<ffi.Char> error, int capacity) call,
  ) {
    final error = calloc<ffi.Char>(_errorCapacity);
    try {
      // The video start/stop entry points share the (error, capacity) tail;
      // call() passes whatever leading arguments belong to the entry point.
      final result = call(error, _errorCapacity);
      if (result != 0) {
        throw StateError(_readError(error));
      }
    } finally {
      calloc.free(error);
    }
  }

  String _readError(ffi.Pointer<ffi.Char> error) {
    final message = error.cast<Utf8>().toDartString();
    return message.isEmpty ? 'Rust transport operation failed.' : message;
  }
}
