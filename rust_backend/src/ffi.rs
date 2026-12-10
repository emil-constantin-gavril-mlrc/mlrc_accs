use std::ffi::{CStr, c_char};
use std::net::{IpAddr, Ipv4Addr, SocketAddr};
use std::ptr;
use std::slice;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicUsize, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender, TryRecvError, TrySendError};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use crate::policy::{LinkState, PolicyEngine};
use crate::transport::{TunnelConfig, TunnelTransport, UdpConfig};
use crate::video::{EncoderSettings, VideoDecoder, VideoEncoder};
use crate::{
    BackendError, CommPreference, CommType, LinkMetrics, OperationMode, Watcher, WatcherConfig,
};

const MAX_FRAME_BYTES: usize = 32 * 1024 * 1024;
const RECEIVE_TIMEOUT: Duration = Duration::from_millis(50);

/// Global switch consulted whenever a Wi-Fi watcher is created. Realtime mode
/// trades retransmissions (latency spikes, worker kills) for counted loss.
static REALTIME_FRAMES: AtomicU32 = AtomicU32::new(0);

/// Process-wide codec sessions. Mirroring runs one encode and/or one decode
/// per device, so globals keep the C ABI small and the Dart side stateless.
static VIDEO_ENCODER: Mutex<Option<VideoEncoder>> = Mutex::new(None);
static VIDEO_DECODER: Mutex<Option<VideoDecoder>> = Mutex::new(None);

/// The fallback policy engine, shared by every policy call so its hysteresis
/// (degrade streaks, dwell timers) survives transport restarts.
static POLICY_ENGINE: Mutex<Option<PolicyEngine>> = Mutex::new(None);

pub struct FfiWatcher {
    outgoing: SyncSender<Vec<u8>>,
    incoming: Receiver<Result<Vec<u8>, String>>,
    stopped: Arc<AtomicBool>,
    acknowledged_bytes: Arc<AtomicUsize>,
    link_metrics: Arc<Mutex<LinkMetrics>>,
    worker: Option<JoinHandle<()>>,
}

fn lock_or_recover<T>(mutex: &Mutex<T>) -> std::sync::MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn write_error(message: &str, buffer: *mut c_char, capacity: usize) {
    if buffer.is_null() || capacity == 0 {
        return;
    }

    let bytes = message.as_bytes();
    let copy_length = bytes.len().min(capacity - 1);
    unsafe {
        ptr::copy_nonoverlapping(bytes.as_ptr(), buffer.cast(), copy_length);
        *buffer.add(copy_length) = 0;
    }
}

fn deliver(
    incoming: &SyncSender<Result<Vec<u8>, String>>,
    mut message: Result<Vec<u8>, String>,
    stopped: &AtomicBool,
) {
    loop {
        match incoming.try_send(message) {
            Ok(()) | Err(TrySendError::Disconnected(_)) => return,
            Err(TrySendError::Full(returned)) => {
                if stopped.load(Ordering::Acquire) {
                    return;
                }
                message = returned;
                thread::sleep(Duration::from_millis(10));
            }
        }
    }
}

fn parse_mode(value: u32) -> Option<OperationMode> {
    match value {
        0 => Some(OperationMode::Transmit),
        1 => Some(OperationMode::Receive),
        _ => None,
    }
}

fn build_watcher(
    mode: OperationMode,
    local_port: u16,
    peer_ipv4: u32,
    peer_port: u16,
    comm: u32,
) -> Result<Watcher, BackendError> {
    let peer = Ipv4Addr::new(
        (peer_ipv4 >> 24) as u8,
        (peer_ipv4 >> 16) as u8,
        (peer_ipv4 >> 8) as u8,
        peer_ipv4 as u8,
    );
    if comm == 1 {
        // USB over the adb tunnel: the cable link is loopback TCP framed by
        // adbd, so the same wire format as the rusb bulk transport applies.
        let tunnel = TunnelConfig {
            listen_port: if mode == OperationMode::Receive {
                Some(local_port)
            } else {
                None
            },
            connect_address: if mode == OperationMode::Transmit {
                Some(SocketAddr::new(IpAddr::V4(peer), peer_port))
            } else {
                None
            },
            ..TunnelConfig::default()
        };
        let transport = TunnelTransport::new(tunnel)?;
        return Ok(Watcher::with_transport(mode, Box::new(transport)));
    }
    Watcher::new(WatcherConfig {
        mode,
        communication: CommPreference::Wifi,
        usb: None,
        wifi: Some(UdpConfig {
            bind_address: SocketAddr::new(IpAddr::V4(Ipv4Addr::UNSPECIFIED), local_port),
            peer_address: SocketAddr::new(IpAddr::V4(peer), peer_port),
            receive_timeout: RECEIVE_TIMEOUT,
            realtime_frames: REALTIME_FRAMES.load(Ordering::Relaxed) != 0,
            ..UdpConfig::default()
        }),
    })
}

/// Builds the Bluetooth watcher transport for the current target:
/// * Windows talks RFCOMM directly (this host is the client; the phone is
///   the SPP server, paired in advance).
/// * Android cannot open Bluetooth sockets from native code (SELinux), so
///   the Kotlin plugin owns the RFCOMM socket and relays bytes through an
///   abstract local socket named by `address`.
fn build_bluetooth_watcher(mode: OperationMode, address: &str) -> Result<Watcher, BackendError> {
    #[cfg(windows)]
    {
        let transport = crate::transport::BtRfcommTransport::new(address)?;
        return Ok(Watcher::with_transport(mode, Box::new(transport)));
    }
    #[cfg(target_os = "android")]
    {
        let transport = crate::transport::BtRelayTransport::new(address)?;
        return Ok(Watcher::with_transport(mode, Box::new(transport)));
    }
    #[cfg(not(any(windows, target_os = "android")))]
    {
        let _ = (mode, address);
        Err(BackendError::Unsupported(
            "the Bluetooth transport is only implemented for Windows and Android".to_owned(),
        ))
    }
}

fn refresh_metrics(stats: &Mutex<LinkMetrics>, watcher: &Watcher) {
    let mut guard = lock_or_recover(stats);
    *guard = watcher.link_metrics();
}

#[allow(clippy::too_many_arguments)]
fn run_worker(
    mut watcher: Watcher,
    mode: OperationMode,
    outgoing: Receiver<Vec<u8>>,
    incoming: SyncSender<Result<Vec<u8>, String>>,
    stopped: Arc<AtomicBool>,
    acknowledged_bytes: Arc<AtomicUsize>,
    link_stats: Arc<Mutex<LinkMetrics>>,
) {
    let bidirectional_control = watcher.communication_type() == CommType::Bluetooth;
    match mode {
        OperationMode::Transmit => {
            let mut pending_frame = None;
            while !stopped.load(Ordering::Acquire) {
                let frame = match pending_frame.take() {
                    Some(frame) => Some(frame),
                    None => match outgoing.recv_timeout(RECEIVE_TIMEOUT) {
                        Ok(frame) => Some(frame),
                        Err(mpsc::RecvTimeoutError::Timeout) => None,
                        Err(mpsc::RecvTimeoutError::Disconnected) => return,
                    },
                };
                if let Some(frame) = frame {
                    match watcher.transmit(&frame) {
                        Ok(()) => {
                            acknowledged_bytes.fetch_add(frame.len(), Ordering::Relaxed);
                        }
                        Err(BackendError::Io(error))
                            if matches!(
                                error.kind(),
                                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                            ) =>
                        {
                            pending_frame = Some(frame);
                            thread::sleep(Duration::from_millis(20));
                        }
                        Err(error) => {
                            deliver(&incoming, Err(error.to_string()), &stopped);
                            return;
                        }
                    }
                }
                refresh_metrics(&link_stats, &watcher);
                if bidirectional_control {
                    match watcher.receive_control() {
                        Ok(frame) => {
                            deliver(&incoming, Ok(frame), &stopped);
                        }
                        Err(BackendError::Io(error))
                            if matches!(
                                error.kind(),
                                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                            ) => {}
                        Err(error) => {
                            deliver(&incoming, Err(error.to_string()), &stopped);
                            return;
                        }
                    }
                }
            }
        }
        OperationMode::Receive => {
            let mut pending_control: Option<Vec<u8>> = None;
            while !stopped.load(Ordering::Acquire) {
                if bidirectional_control && pending_control.is_none() {
                    match outgoing.try_recv() {
                        Ok(frame) => pending_control = Some(frame),
                        Err(TryRecvError::Empty) => {}
                        Err(TryRecvError::Disconnected) => return,
                    }
                }
                if bidirectional_control {
                    if let Some(frame) = pending_control.as_deref() {
                        match watcher.send_control(frame) {
                            Ok(()) => pending_control = None,
                            Err(BackendError::Io(error))
                                if matches!(
                                    error.kind(),
                                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                                ) => {}
                            Err(error) => {
                                deliver(&incoming, Err(error.to_string()), &stopped);
                                return;
                            }
                        }
                    }
                }
                match watcher.receive() {
                    Ok(frame) => deliver(&incoming, Ok(frame), &stopped),
                    Err(BackendError::Io(error))
                        if matches!(
                            error.kind(),
                            std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                        ) => {}
                    Err(error) => {
                        deliver(&incoming, Err(error.to_string()), &stopped);
                        return;
                    }
                }
                refresh_metrics(&link_stats, &watcher);
            }
        }
    }
}

/// Shared plumbing for every watcher entry point: worker thread, channels,
/// and the heap handle the Dart side owns.
fn spawn_watcher(watcher: Watcher, mode: OperationMode) -> *mut FfiWatcher {
    let (outgoing_sender, outgoing_receiver) = mpsc::sync_channel(4);
    let (incoming_sender, incoming_receiver) = mpsc::sync_channel(4);
    let stopped = Arc::new(AtomicBool::new(false));
    let worker_stopped = Arc::clone(&stopped);
    let acknowledged_bytes = Arc::new(AtomicUsize::new(0));
    let worker_acknowledged_bytes = Arc::clone(&acknowledged_bytes);
    let link_metrics = Arc::new(Mutex::new(LinkMetrics::default()));
    let worker_link_metrics = Arc::clone(&link_metrics);
    let worker = thread::spawn(move || {
        let panic_sender = incoming_sender.clone();
        let panic_stopped = Arc::clone(&worker_stopped);
        let outcome = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            run_worker(
                watcher,
                mode,
                outgoing_receiver,
                incoming_sender,
                worker_stopped,
                worker_acknowledged_bytes,
                worker_link_metrics,
            )
        }));
        if let Err(payload) = outcome {
            let detail = payload
                .downcast_ref::<&str>()
                .map(|message| message.to_string())
                .or_else(|| payload.downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "unknown panic".to_owned());
            deliver(
                &panic_sender,
                Err(format!("transport worker panicked: {detail}")),
                &panic_stopped,
            );
        }
    });

    Box::into_raw(Box::new(FfiWatcher {
        outgoing: outgoing_sender,
        incoming: incoming_receiver,
        stopped,
        acknowledged_bytes,
        link_metrics,
        worker: Some(worker),
    }))
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_start(
    mode: u32,
    local_port: u16,
    peer_ipv4: u32,
    peer_port: u16,
    comm: u32,
    output: *mut *mut FfiWatcher,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if output.is_null() {
        write_error(
            "watcher output pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    unsafe {
        *output = ptr::null_mut();
    }
    if peer_port == 0 {
        write_error("peer port must not be zero", error_buffer, error_capacity);
        return -1;
    }

    let mode = match parse_mode(mode) {
        Some(mode) => mode,
        None => {
            write_error(
                "watcher mode must be 0 (transmit) or 1 (receive)",
                error_buffer,
                error_capacity,
            );
            return -1;
        }
    };
    if comm > 1 {
        write_error(
            "communication kind must be 0 (Wi-Fi UDP) or 1 (USB over adb tunnel); \
             Bluetooth uses mlrc_watcher_start_bluetooth",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    let watcher = match build_watcher(mode, local_port, peer_ipv4, peer_port, comm) {
        Ok(watcher) => watcher,
        Err(error) => {
            write_error(&error.to_string(), error_buffer, error_capacity);
            return -1;
        }
    };

    unsafe {
        *output = spawn_watcher(watcher, mode);
    }
    0
}

/// Starts a Bluetooth session. `address` is platform-specific:
/// * Windows: the peer's BD_ADDR, e.g. `"AA:BB:CC:DD:EE:FF"` (must be paired).
/// * Android: the Kotlin relay socket name, e.g. `"mlrc_bt_relay"`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_start_bluetooth(
    mode: u32,
    address: *const c_char,
    output: *mut *mut FfiWatcher,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if output.is_null() {
        write_error(
            "watcher output pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    unsafe {
        *output = ptr::null_mut();
    }
    let mode = match parse_mode(mode) {
        Some(mode) => mode,
        None => {
            write_error(
                "watcher mode must be 0 (transmit) or 1 (receive)",
                error_buffer,
                error_capacity,
            );
            return -1;
        }
    };
    if address.is_null() {
        write_error(
            "bluetooth address pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    let address = match unsafe { CStr::from_ptr(address) }.to_str() {
        Ok(address) => address,
        Err(_) => {
            write_error(
                "bluetooth address is not valid UTF-8",
                error_buffer,
                error_capacity,
            );
            return -1;
        }
    };
    if address.is_empty() {
        write_error(
            "bluetooth address must not be empty",
            error_buffer,
            error_capacity,
        );
        return -1;
    }

    let watcher = match build_bluetooth_watcher(mode, address) {
        Ok(watcher) => watcher,
        Err(error) => {
            write_error(&error.to_string(), error_buffer, error_capacity);
            return -1;
        }
    };

    unsafe {
        *output = spawn_watcher(watcher, mode);
    }
    0
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_send(
    watcher: *mut FfiWatcher,
    data: *const u8,
    length: usize,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if watcher.is_null() || data.is_null() {
        write_error(
            "watcher or frame pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    if length > MAX_FRAME_BYTES {
        write_error(
            "frame exceeds the 32 MiB transport limit",
            error_buffer,
            error_capacity,
        );
        return -1;
    }

    let frame = unsafe { slice::from_raw_parts(data, length) }.to_vec();
    let watcher = unsafe { &*watcher };
    match watcher.outgoing.try_send(frame) {
        Ok(()) => 0,
        Err(TrySendError::Full(_)) => {
            write_error(
                "transmit queue is full; retry after polling",
                error_buffer,
                error_capacity,
            );
            -1
        }
        Err(TrySendError::Disconnected(_)) => {
            write_error("transmit worker has stopped", error_buffer, error_capacity);
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_acknowledged_bytes(watcher: *mut FfiWatcher) -> usize {
    if watcher.is_null() {
        return 0;
    }
    unsafe { &*watcher }
        .acknowledged_bytes
        .load(Ordering::Relaxed)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_poll(
    watcher: *mut FfiWatcher,
    output_data: *mut *mut u8,
    output_length: *mut usize,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if watcher.is_null() || output_data.is_null() || output_length.is_null() {
        write_error(
            "watcher or frame output pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    unsafe {
        *output_data = ptr::null_mut();
        *output_length = 0;
    }

    let watcher = unsafe { &*watcher };
    match watcher.incoming.try_recv() {
        Ok(Ok(frame)) => {
            let frame = frame.into_boxed_slice();
            unsafe {
                *output_length = frame.len();
                *output_data = Box::into_raw(frame) as *mut u8;
            }
            1
        }
        Ok(Err(error)) => {
            write_error(&error, error_buffer, error_capacity);
            -1
        }
        Err(TryRecvError::Empty) => 0,
        Err(TryRecvError::Disconnected) => {
            write_error("receive worker has stopped", error_buffer, error_capacity);
            -1
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_buffer_free(data: *mut u8, length: usize) {
    if !data.is_null() {
        let frame = ptr::slice_from_raw_parts_mut(data, length);
        unsafe {
            drop(Box::from_raw(frame));
        }
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_stop(watcher: *mut FfiWatcher) {
    if watcher.is_null() {
        return;
    }

    let mut watcher = unsafe { Box::from_raw(watcher) };
    watcher.stopped.store(true, Ordering::Release);
    if let Some(worker) = watcher.worker.take() {
        thread::spawn(move || {
            let _ = worker.join();
            drop(watcher);
        });
    } else {
        drop(watcher);
    }
}

/// Enables (1) or disables (0) realtime mode for every subsequently started
/// Wi-Fi watcher: one send attempt per frame, counted loss instead of
/// retransmission stalls. Call this before starting a mirroring session.
#[unsafe(no_mangle)]
pub extern "C" fn mlrc_set_realtime_frames(enabled: i32) {
    REALTIME_FRAMES.store(i32::from(enabled != 0) as u32, Ordering::Relaxed);
}

/// Link-quality snapshot mirroring [`LinkMetrics`] for the C ABI; the frame
/// counters are intentionally omitted (the policy consumes the rates).
#[repr(C)]
#[derive(Clone, Copy, Debug, Default)]
pub struct FfiLinkMetricsC {
    pub round_trip_ms: f64,
    pub jitter_ms: f64,
    pub goodput_kbps: f64,
    pub loss_permille: f64,
    pub age_ms: f64,
}

/// Copies the live link metrics of a running watcher. Returns 0 on success,
/// -1 for null pointers.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_watcher_link_stats(
    watcher: *mut FfiWatcher,
    output: *mut FfiLinkMetricsC,
) -> i32 {
    if watcher.is_null() || output.is_null() {
        return -1;
    }
    let handle = unsafe { &*watcher };
    let metrics = lock_or_recover(&handle.link_metrics);
    unsafe {
        *output = FfiLinkMetricsC {
            round_trip_ms: metrics.round_trip_ms,
            jitter_ms: metrics.jitter_ms,
            goodput_kbps: metrics.goodput_kbps,
            loss_permille: metrics.loss_permille,
            age_ms: metrics.age_ms,
        };
    }
    0
}

// --- video codec entry points ---------------------------------------------

/// Starts the process-wide H.264 encoder (transmit side). Replaces any
/// running encoder. Dimensions cap the encoded size; the actual size follows
/// the captured frames (never upscaled).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_video_start_encode(
    bitrate_kbps: i32,
    fps: i32,
    gop_frames: i32,
    max_width: i32,
    max_height: i32,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if bitrate_kbps <= 0 || fps <= 0 || gop_frames <= 0 || max_width < 16 || max_height < 16 {
        write_error(
            "video encoder settings must be positive with dimensions >= 16",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    let settings = EncoderSettings {
        bitrate_kbps: bitrate_kbps.max(50) as u32,
        fps: fps.clamp(1, 60) as u32,
        gop_frames: gop_frames.max(1) as u32,
    };
    let encoder = match VideoEncoder::new(settings, max_width as u32, max_height as u32) {
        Ok(encoder) => encoder,
        Err(message) => {
            write_error(&message, error_buffer, error_capacity);
            return -1;
        }
    };
    *lock_or_recover(&VIDEO_ENCODER) = Some(encoder);
    0
}

/// Encodes one captured JPEG into a complete MVID frame. Returns 1 when a
/// frame was produced (the caller frees it with `mlrc_buffer_free`), 0 when
/// the rate controller skipped the frame (send nothing), -1 on error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_video_encode(
    jpeg: *const u8,
    jpeg_len: usize,
    output_data: *mut *mut u8,
    output_length: *mut usize,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if jpeg.is_null() || output_data.is_null() || output_length.is_null() {
        write_error("video encode pointer is null", error_buffer, error_capacity);
        return -1;
    }
    unsafe {
        *output_data = ptr::null_mut();
        *output_length = 0;
    }
    if jpeg_len == 0 || jpeg_len > MAX_FRAME_BYTES {
        write_error("JPEG frame size out of range", error_buffer, error_capacity);
        return -1;
    }

    let mut slot = lock_or_recover(&VIDEO_ENCODER);
    let Some(encoder) = slot.as_mut() else {
        write_error("no video encoder is running", error_buffer, error_capacity);
        return -1;
    };
    let jpeg = unsafe { slice::from_raw_parts(jpeg, jpeg_len) };
    match encoder.encode_jpeg(jpeg) {
        Err(message) => {
            write_error(&message, error_buffer, error_capacity);
            -1
        }
        Ok(None) => 0,
        Ok(Some(frame)) => {
            let frame = frame.into_boxed_slice();
            unsafe {
                *output_length = frame.len();
                *output_data = Box::into_raw(frame) as *mut u8;
            }
            1
        }
    }
}

/// Rebuilds the running encoder with a new rate profile and size caps; the
/// next emitted frame is an IDR. Returns -1 when no encoder is running.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_video_apply_profile(
    bitrate_kbps: i32,
    fps: i32,
    gop_frames: i32,
    max_width: i32,
    max_height: i32,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if bitrate_kbps < 0 || fps <= 0 || gop_frames <= 0 || max_width < 16 || max_height < 16 {
        write_error(
            "video profile values are out of range",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    let mut slot = lock_or_recover(&VIDEO_ENCODER);
    let Some(encoder) = slot.as_mut() else {
        write_error("no video encoder is running", error_buffer, error_capacity);
        return -1;
    };
    let settings = EncoderSettings {
        bitrate_kbps: bitrate_kbps.max(50) as u32,
        fps: fps.clamp(1, 60) as u32,
        gop_frames: gop_frames.max(1) as u32,
    };
    match encoder.apply_profile(settings, max_width as u32, max_height as u32) {
        Ok(()) => 0,
        Err(message) => {
            write_error(&message, error_buffer, error_capacity);
            -1
        }
    }
}

/// Forces the next emitted frame to be an IDR (receiver desync, post-handover).
#[unsafe(no_mangle)]
pub extern "C" fn mlrc_video_force_keyframe() -> i32 {
    let mut slot = lock_or_recover(&VIDEO_ENCODER);
    match slot.as_mut() {
        Some(encoder) => {
            encoder.request_keyframe();
            0
        }
        None => -1,
    }
}

/// Stops the encoder, if any.
#[unsafe(no_mangle)]
pub extern "C" fn mlrc_video_stop_encode() -> i32 {
    *lock_or_recover(&VIDEO_ENCODER) = None;
    0
}

/// Starts the process-wide H.264 decoder (receive side). Idempotent: replaces
/// any running decoder with a fresh one.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_video_start_decode(
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    match VideoDecoder::new() {
        Ok(decoder) => {
            *lock_or_recover(&VIDEO_DECODER) = Some(decoder);
            0
        }
        Err(message) => {
            write_error(&message, error_buffer, error_capacity);
            -1
        }
    }
}

/// Clears decoder state after a gap in the stream (transport switch, lost
/// keyframe). Returns -1 when no decoder is running.
#[unsafe(no_mangle)]
pub extern "C" fn mlrc_video_reset_decode() -> i32 {
    let mut slot = lock_or_recover(&VIDEO_DECODER);
    match slot.as_mut() {
        Some(decoder) => match decoder.reset() {
            Ok(()) => 0,
            Err(_) => -1,
        },
        None => -1,
    }
}

/// Decodes one MVID frame into RGBA bytes. Returns 1 when a video frame was
/// produced (`output_rgba` freed via `mlrc_buffer_free`), 0 when the decoder
/// is still buffering (send nothing yet), -1 on error.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_video_decode(
    data: *const u8,
    length: usize,
    output_rgba: *mut *mut u8,
    output_length: *mut usize,
    output_width: *mut i32,
    output_height: *mut i32,
    output_pts_ms: *mut i32,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    if data.is_null()
        || output_rgba.is_null()
        || output_length.is_null()
        || output_width.is_null()
        || output_height.is_null()
        || output_pts_ms.is_null()
    {
        write_error("video decode pointer is null", error_buffer, error_capacity);
        return -1;
    }
    unsafe {
        *output_rgba = ptr::null_mut();
        *output_length = 0;
        *output_width = 0;
        *output_height = 0;
        *output_pts_ms = 0;
    }
    if length == 0 || length > MAX_FRAME_BYTES {
        write_error(
            "video frame size out of range",
            error_buffer,
            error_capacity,
        );
        return -1;
    }

    let mut slot = lock_or_recover(&VIDEO_DECODER);
    let Some(decoder) = slot.as_mut() else {
        write_error("no video decoder is running", error_buffer, error_capacity);
        return -1;
    };
    let bytes = unsafe { slice::from_raw_parts(data, length) };
    match decoder.decode(bytes) {
        Err(message) => {
            write_error(&message, error_buffer, error_capacity);
            -1
        }
        Ok(None) => 0,
        Ok(Some(frame)) => {
            let rgba = frame.rgba.into_boxed_slice();
            unsafe {
                *output_length = rgba.len();
                *output_rgba = Box::into_raw(rgba) as *mut u8;
                *output_width = frame.width as i32;
                *output_height = frame.height as i32;
                *output_pts_ms = frame.pts_ms as i32;
            }
            1
        }
    }
}

/// Stops the decoder, if any.
#[unsafe(no_mangle)]
pub extern "C" fn mlrc_video_stop_decode() -> i32 {
    *lock_or_recover(&VIDEO_DECODER) = None;
    0
}

// --- fallback policy entry points ------------------------------------------
//
// The comm encoding matches the watcher `comm` argument: 0 = Wi-Fi, 1 = USB,
// 2 = Bluetooth. Candidate `state`: 0 = unavailable, 1 = prior estimate
// (no measurement yet), 2 = measured (metrics below are fresh).

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct FfiPolicyCandidateC {
    pub comm: i32,
    pub state: i32,
    pub metrics: FfiLinkMetricsC,
}

#[repr(C)]
pub struct FfiPolicyDecisionC {
    /// -1 keeps the current transport; otherwise the comm kind to switch to.
    pub switch_comm: i32,
    pub still_image: i32,
    pub max_width: i32,
    pub max_height: i32,
    pub fps: i32,
    pub bitrate_kbps: i32,
    pub gop_frames: i32,
    pub reason: [c_char; 256],
}

fn comm_type_from_wire(value: i32) -> Option<CommType> {
    match value {
        0 => Some(CommType::Wifi),
        1 => Some(CommType::Usb),
        2 => Some(CommType::Bluetooth),
        _ => None,
    }
}

fn comm_type_to_wire(kind: CommType) -> i32 {
    match kind {
        CommType::Wifi => 0,
        CommType::Usb => 1,
        CommType::Bluetooth => 2,
    }
}

fn metrics_from_c(value: FfiLinkMetricsC) -> LinkMetrics {
    LinkMetrics {
        round_trip_ms: value.round_trip_ms,
        jitter_ms: value.jitter_ms,
        goodput_kbps: value.goodput_kbps,
        loss_permille: value.loss_permille,
        frames_sent: 0,
        frames_failed: 0,
        age_ms: value.age_ms,
    }
}

/// Advances the fallback policy one tick. `current_metrics` may be null when
/// the current link has no measurements yet. Returns 0 when a decision was
/// written, -1 on invalid arguments.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn mlrc_policy_evaluate(
    current_comm: i32,
    current_metrics: *const FfiLinkMetricsC,
    candidates: *const FfiPolicyCandidateC,
    candidate_count: i32,
    output: *mut FfiPolicyDecisionC,
    error_buffer: *mut c_char,
    error_capacity: usize,
) -> i32 {
    let current = match comm_type_from_wire(current_comm) {
        Some(current) => current,
        None => {
            write_error(
                "current comm must be 0 (Wi-Fi), 1 (USB) or 2 (Bluetooth)",
                error_buffer,
                error_capacity,
            );
            return -1;
        }
    };
    if output.is_null() {
        write_error(
            "policy decision output pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }
    if candidate_count < 0 || (candidate_count > 0 && candidates.is_null()) {
        write_error(
            "policy candidate array pointer is null",
            error_buffer,
            error_capacity,
        );
        return -1;
    }

    let mut listed = Vec::new();
    for candidate in unsafe { slice::from_raw_parts(candidates, candidate_count as usize) } {
        let kind = match comm_type_from_wire(candidate.comm) {
            Some(kind) => kind,
            None => {
                write_error(
                    "candidate comm is out of range",
                    error_buffer,
                    error_capacity,
                );
                return -1;
            }
        };
        let state = match candidate.state {
            0 => LinkState::Unavailable,
            1 => LinkState::Prior,
            2 => LinkState::Measured(metrics_from_c(candidate.metrics)),
            _ => {
                write_error(
                    "candidate state must be 0, 1 or 2",
                    error_buffer,
                    error_capacity,
                );
                return -1;
            }
        };
        listed.push((kind, state));
    }

    let current_snapshot = unsafe {
        current_metrics
            .as_ref()
            .map(|metrics| metrics_from_c(*metrics))
    };

    let decision = {
        let mut slot = lock_or_recover(&POLICY_ENGINE);
        let engine = slot.get_or_insert_with(PolicyEngine::new);
        engine.evaluate(current, current_snapshot.as_ref(), &listed)
    };

    let profile = decision.profile;
    let reason = decision.reason;
    unsafe {
        (*output).switch_comm = match decision.switch_to {
            Some(kind) => comm_type_to_wire(kind),
            None => -1,
        };
        (*output).still_image = i32::from(profile.still_image_mode);
        (*output).max_width = profile.max_width as i32;
        (*output).max_height = profile.max_height as i32;
        (*output).fps = profile.fps as i32;
        (*output).bitrate_kbps = profile.bitrate_kbps as i32;
        (*output).gop_frames = profile.gop_frames as i32;
    }
    write_error(&reason, unsafe { (*output).reason.as_mut_ptr() }, 256);
    0
}

/// Clears the policy hysteresis (streaks, dwell timers). Call when the user
/// explicitly reconfigures the session or after a manual transport override.
#[unsafe(no_mangle)]
pub extern "C" fn mlrc_policy_reset() -> i32 {
    let mut slot = lock_or_recover(&POLICY_ENGINE);
    if let Some(engine) = slot.as_mut() {
        engine.reset();
    }
    0
}

#[cfg(test)]
mod tests {
    use std::ffi::{CStr, c_char};
    use std::net::UdpSocket;
    use std::thread;
    use std::time::{Duration, Instant};

    use super::*;

    fn cstr(buffer: &[c_char]) -> String {
        unsafe { CStr::from_ptr(buffer.as_ptr()) }
            .to_string_lossy()
            .into_owned()
    }

    fn unused_udp_port() -> u16 {
        UdpSocket::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap()
            .port()
    }

    #[test]
    fn ffi_watchers_exchange_a_frame_over_loopback() {
        let sender_port = unused_udp_port();
        let receiver_port = unused_udp_port();
        let mut error = [0 as c_char; 256];
        let mut sender = ptr::null_mut();
        let mut receiver = ptr::null_mut();

        assert_eq!(
            unsafe {
                mlrc_watcher_start(
                    0,
                    sender_port,
                    u32::from_be_bytes([127, 0, 0, 1]),
                    receiver_port,
                    0,
                    &mut sender,
                    error.as_mut_ptr(),
                    error.len(),
                )
            },
            0,
            "{}",
            unsafe { std::ffi::CStr::from_ptr(error.as_ptr()) }.to_string_lossy()
        );
        assert_eq!(
            unsafe {
                mlrc_watcher_start(
                    1,
                    receiver_port,
                    u32::from_be_bytes([127, 0, 0, 1]),
                    sender_port,
                    0,
                    &mut receiver,
                    error.as_mut_ptr(),
                    error.len(),
                )
            },
            0,
            "{}",
            unsafe { std::ffi::CStr::from_ptr(error.as_ptr()) }.to_string_lossy()
        );

        let frame = b"flutter-to-rust-over-udp";
        assert_eq!(
            unsafe {
                mlrc_watcher_send(
                    sender,
                    frame.as_ptr(),
                    frame.len(),
                    error.as_mut_ptr(),
                    error.len(),
                )
            },
            0
        );

        let deadline = Instant::now() + Duration::from_secs(2);
        let mut received = false;
        while Instant::now() < deadline {
            let mut data = ptr::null_mut();
            let mut length = 0;
            let result = unsafe {
                mlrc_watcher_poll(
                    receiver,
                    &mut data,
                    &mut length,
                    error.as_mut_ptr(),
                    error.len(),
                )
            };
            if result == 1 {
                let bytes = unsafe { slice::from_raw_parts(data, length) };
                assert_eq!(bytes, frame);
                unsafe { mlrc_buffer_free(data, length) };
                received = true;
                break;
            }
            assert_eq!(result, 0);
            thread::sleep(Duration::from_millis(10));
        }

        let mut stats = FfiLinkMetricsC::default();
        let mut refreshed = false;
        for _ in 0..40 {
            assert_eq!(unsafe { mlrc_watcher_link_stats(sender, &mut stats) }, 0);
            if stats.age_ms.is_finite() {
                refreshed = true;
                break;
            }
            thread::sleep(Duration::from_millis(25));
        }
        assert!(refreshed, "transmit worker never refreshed link stats");
        assert!(stats.round_trip_ms >= 0.0);

        unsafe {
            mlrc_watcher_stop(sender);
            mlrc_watcher_stop(receiver);
        }
        assert!(received, "receiver did not receive the transmitted frame");
    }

    #[test]
    fn realtime_send_failures_do_not_kill_the_worker() {
        mlrc_set_realtime_frames(1);
        let sender_port = unused_udp_port();
        // An open port that never answers ACKs: the realtime sender must
        // count the loss and stay alive instead of ending the session.
        let silent_peer = UdpSocket::bind("127.0.0.1:0").unwrap();
        let silent_port = silent_peer.local_addr().unwrap().port();

        let mut error = [0 as c_char; 256];
        let mut sender = ptr::null_mut();
        assert_eq!(
            unsafe {
                mlrc_watcher_start(
                    0,
                    sender_port,
                    u32::from_be_bytes([127, 0, 0, 1]),
                    silent_port,
                    0,
                    &mut sender,
                    error.as_mut_ptr(),
                    error.len(),
                )
            },
            0,
            "{}",
            cstr(&error)
        );

        let frame = vec![7u8; 64];
        for _ in 0..3 {
            assert_eq!(
                unsafe {
                    mlrc_watcher_send(
                        sender,
                        frame.as_ptr(),
                        frame.len(),
                        error.as_mut_ptr(),
                        error.len(),
                    )
                },
                0,
                "{}",
                cstr(&error)
            );
        }

        let mut alive = true;
        for _ in 0..20 {
            let mut data = ptr::null_mut();
            let mut length = 0usize;
            let result = unsafe {
                mlrc_watcher_poll(
                    sender,
                    &mut data,
                    &mut length,
                    error.as_mut_ptr(),
                    error.len(),
                )
            };
            if result == -1 {
                alive = false;
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        unsafe {
            mlrc_watcher_stop(sender);
        }
        mlrc_set_realtime_frames(0);
        assert!(
            alive,
            "realtime mode must count loss, not stop the worker: {}",
            cstr(&error)
        );
    }

    fn sample_jpeg(width: u32, height: u32, phase: u8) -> Vec<u8> {
        let pixels: Vec<u8> = (0..(width * height))
            .flat_map(|index| {
                let x = (index % width) as u8;
                let y = (index / width) as u8;
                [x.wrapping_add(phase), y.wrapping_mul(3), 90]
            })
            .collect();
        let mut encoded = Vec::new();
        {
            let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut encoded, 85);
            encoder
                .encode(&pixels, width, height, image::ExtendedColorType::Rgb8)
                .expect("sample JPEG encodes");
        }
        encoded
    }

    #[test]
    fn ffi_video_pipeline_encodes_and_decodes() {
        let mut error = [0 as c_char; 256];
        assert_eq!(
            unsafe {
                mlrc_video_start_encode(800, 10, 20, 320, 240, error.as_mut_ptr(), error.len())
            },
            0,
            "{}",
            cstr(&error)
        );

        let jpeg = sample_jpeg(160, 120, 40);
        let mut au = ptr::null_mut();
        let mut au_len = 0usize;
        let first = unsafe {
            mlrc_video_encode(
                jpeg.as_ptr(),
                jpeg.len(),
                &mut au,
                &mut au_len,
                error.as_mut_ptr(),
                error.len(),
            )
        };
        assert_eq!(
            first,
            1,
            "the forced IDR must emit a frame: {}",
            cstr(&error)
        );
        assert!(au_len > 20);
        assert_eq!(
            unsafe { *au },
            b'M',
            "the frame must start with the MVID magic"
        );

        let jpeg2 = sample_jpeg(160, 120, 150);
        let mut au2 = ptr::null_mut();
        let mut au2_len = 0usize;
        let second = unsafe {
            mlrc_video_encode(
                jpeg2.as_ptr(),
                jpeg2.len(),
                &mut au2,
                &mut au2_len,
                error.as_mut_ptr(),
                error.len(),
            )
        };
        assert!(
            second >= 0,
            "the second frame must not fail: {}",
            cstr(&error)
        );

        assert_eq!(
            unsafe { mlrc_video_start_decode(error.as_mut_ptr(), error.len()) },
            0,
            "{}",
            cstr(&error)
        );
        let mut rgba = ptr::null_mut();
        let mut rgba_len = 0usize;
        let mut width = 0i32;
        let mut height = 0i32;
        let mut pts = 0i32;
        let mut decoded = unsafe {
            mlrc_video_decode(
                au,
                au_len,
                &mut rgba,
                &mut rgba_len,
                &mut width,
                &mut height,
                &mut pts,
                error.as_mut_ptr(),
                error.len(),
            )
        };
        assert_ne!(
            decoded,
            -1,
            "decode of the IDR must not fail: {}",
            cstr(&error)
        );
        if decoded == 0 && second == 1 {
            decoded = unsafe {
                mlrc_video_decode(
                    au2,
                    au2_len,
                    &mut rgba,
                    &mut rgba_len,
                    &mut width,
                    &mut height,
                    &mut pts,
                    error.as_mut_ptr(),
                    error.len(),
                )
            };
        }
        assert_eq!(
            decoded,
            1,
            "a frame must emerge within the first two AUs: {}",
            cstr(&error)
        );
        assert_eq!((width, height), (160, 120));
        assert_eq!(rgba_len, (width * height * 4) as usize);

        unsafe {
            mlrc_buffer_free(au, au_len);
            if second == 1 {
                mlrc_buffer_free(au2, au2_len);
            }
            mlrc_buffer_free(rgba, rgba_len);
            mlrc_video_stop_encode();
            mlrc_video_stop_decode();
        }
    }

    #[test]
    fn ffi_policy_hands_over_after_repeated_degradation() {
        mlrc_policy_reset();
        let degraded_wifi = FfiLinkMetricsC {
            round_trip_ms: 300.0,
            jitter_ms: 20.0,
            goodput_kbps: 4000.0,
            loss_permille: 40.0,
            age_ms: 100.0,
        };
        let healthy_usb = FfiLinkMetricsC {
            round_trip_ms: 2.0,
            jitter_ms: 0.5,
            goodput_kbps: 20000.0,
            loss_permille: 0.0,
            age_ms: 100.0,
        };
        let candidates = [
            FfiPolicyCandidateC {
                comm: 0,
                state: 2,
                metrics: degraded_wifi,
            },
            FfiPolicyCandidateC {
                comm: 1,
                state: 2,
                metrics: healthy_usb,
            },
        ];
        let mut decision = FfiPolicyDecisionC {
            switch_comm: -1,
            still_image: 0,
            max_width: 0,
            max_height: 0,
            fps: 0,
            bitrate_kbps: 0,
            gop_frames: 0,
            reason: [0 as c_char; 256],
        };
        let mut error = [0 as c_char; 256];

        let mut switched = None;
        for _ in 0..6 {
            assert_eq!(
                unsafe {
                    mlrc_policy_evaluate(
                        0,
                        &degraded_wifi,
                        candidates.as_ptr(),
                        candidates.len() as i32,
                        &mut decision,
                        error.as_mut_ptr(),
                        error.len(),
                    )
                },
                0,
                "{}",
                cstr(&error)
            );
            if decision.switch_comm != -1 {
                switched = Some(decision.switch_comm);
                break;
            }
        }
        assert_eq!(
            switched,
            Some(1),
            "a healthy USB link must win after three degraded samples"
        );
        assert!(!decision.max_width.is_negative() && decision.max_width > 0);
        assert!(decision.fps > 0 && decision.gop_frames > 0);
        let reason = unsafe { CStr::from_ptr(decision.reason.as_ptr()) }
            .to_string_lossy()
            .into_owned();
        assert!(
            !reason.is_empty(),
            "the decision must carry a human-readable reason"
        );
        mlrc_policy_reset();
    }
}
