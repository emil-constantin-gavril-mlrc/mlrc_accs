//! Bluetooth transport for Android: a byte relay over an Android `LocalSocket`
//! (abstract Unix namespace).
//!
//! Android SELinux forbids app-native RFCOMM sockets created from Rust, so the
//! Kotlin side owns the real Bluetooth socket (created via the Android
//! `BluetoothAdapter` API, which passes the permission checks) and pumps bytes
//! between it and a `LocalServerSocket`. This transport connects to that local
//! socket and speaks the shared length-prefixed framing, which keeps the Rust
//! worker loop identical across all transports.
//!
//! The relay stream is reliable (Unix socket), so no ACK layer is needed.

use std::io;
use std::mem::offset_of;
use std::os::fd::FromRawFd;
use std::os::unix::net::UnixStream;
use std::time::{Duration, Instant};

use crate::{BackendError, CommType, LinkMetrics};

use super::Transport;
use super::framing::{self, StreamFramer};

const DEFAULT_READ_TIMEOUT: Duration = Duration::from_millis(50);
/// Bounds every write, matching the Windows RFCOMM transport's send timeout.
/// The Kotlin accept loop accepts the relay dial before the RFCOMM pump is
/// running (it waits on the PC's connect afterwards), so a transmit session
/// started before the PC joins has a connected socket with no drain path:
/// without this timeout the worker could block inside `write_all` until the
/// kernel buffer fills, and `mlrc_watcher_stop`'s join would hang the UI.
/// A timeout invalidates the socket (partial frame bytes die with it) and
/// the next attempt dials a fresh stream. 2 s dwarfs a full 60 KB IDR drain
/// through a healthy pump (~400 ms), so it only fires on a stalled bridge.
const WRITE_TIMEOUT: Duration = Duration::from_millis(2000);
const MAX_FRAME_BYTES: usize = 32 * 1024 * 1024;
const SUN_PATH_CAPACITY: usize = 108;

/// Android `LocalServerSocket("name")` listens on the abstract Unix path
/// `\0name`. std has no stable abstract-namespace constructor
/// (`SocketAddr::from_path_with_length` is unstable), so sockaddr_un is
/// built by hand and dialed with libc::connect — bionic layout:
/// `sa_family_t sun_family` + `[u8; 108] sun_path`, and the connect
/// length deliberately counts the embedded NUL without a trailing one.
#[repr(C)]
struct SockAddrUn {
    sun_family: libc::sa_family_t,
    sun_path: [u8; SUN_PATH_CAPACITY],
}

fn dial_abstract(name: &str) -> Result<UnixStream, io::Error> {
    let name_bytes = name.as_bytes();
    debug_assert!(
        !name_bytes.is_empty()
            && !name_bytes.contains(&0)
            && name_bytes.len() + 1 <= SUN_PATH_CAPACITY
    );
    let fd = unsafe { libc::socket(libc::AF_UNIX, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    let mut address = SockAddrUn {
        // libc::AF_UNIX is c_int on bionic; sockaddr_un's field is u16.
        sun_family: libc::AF_UNIX as libc::sa_family_t,
        sun_path: [0u8; SUN_PATH_CAPACITY],
    };
    address.sun_path[0] = 0;
    address.sun_path[1..name_bytes.len() + 1].copy_from_slice(name_bytes);
    let length = offset_of!(SockAddrUn, sun_path) + 1 + name_bytes.len();
    let connected = unsafe {
        libc::connect(
            fd,
            &address as *const SockAddrUn as *const libc::sockaddr,
            length as libc::socklen_t,
        )
    };
    if connected != 0 {
        let error = io::Error::last_os_error();
        unsafe { libc::close(fd) };
        return Err(error);
    }
    Ok(unsafe { UnixStream::from_raw_fd(fd) })
}

pub struct BtRelayTransport {
    name: String,
    stream: Option<UnixStream>,
    framer: StreamFramer,
    last_receive_at: Option<Instant>,
    read_timeout: Duration,
    last_connect_attempt: Option<Instant>,
    connect_retry_delay: Duration,
    window_started: Instant,
    window_bytes: usize,
    goodput_kbps: f64,
}

impl BtRelayTransport {
    pub fn new(relay_name: &str) -> Result<Self, BackendError> {
        let name_bytes = relay_name.as_bytes();
        if name_bytes.is_empty()
            || name_bytes.contains(&0)
            || name_bytes.len() + 1 > SUN_PATH_CAPACITY
        {
            return Err(BackendError::Configuration(format!(
                "invalid relay socket name {relay_name:?}: must be 1..=107 bytes with no NUL"
            )));
        }
        Ok(Self {
            name: relay_name.to_owned(),
            stream: None,
            framer: StreamFramer::new(),
            last_receive_at: None,
            read_timeout: DEFAULT_READ_TIMEOUT,
            last_connect_attempt: None,
            connect_retry_delay: Duration::from_millis(400),
            window_started: Instant::now(),
            window_bytes: 0,
            goodput_kbps: 0.0,
        })
    }

    /// Tries (re)connecting to the Kotlin relay. The relay server exists as
    /// soon as the Kotlin Bluetooth server task starts, so missing connections
    /// are retried with a delay instead of being fatal.
    fn ensure_stream(&mut self) -> Result<bool, BackendError> {
        if self.stream.is_some() {
            return Ok(true);
        }
        if self
            .last_connect_attempt
            .is_some_and(|attempted| attempted.elapsed() < self.connect_retry_delay)
        {
            return Ok(false);
        }
        self.last_connect_attempt = Some(Instant::now());
        match dial_abstract(&self.name) {
            Ok(stream) => {
                let _ = stream.set_read_timeout(Some(self.read_timeout));
                let _ = stream.set_write_timeout(Some(WRITE_TIMEOUT));
                self.framer.reset();
                self.last_receive_at = None;
                self.stream = Some(stream);
                Ok(true)
            }
            // ENOENT: the Kotlin relay has not started yet. EAGAIN: the
            // listener backlog is momentarily full. Both are retryable.
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::NotFound
                        | io::ErrorKind::ConnectionRefused
                        | io::ErrorKind::WouldBlock
                ) =>
            {
                Ok(false)
            }
            Err(error) => Err(BackendError::Transport(format!(
                "cannot connect to the Bluetooth relay socket {:?}: {error}",
                self.name
            ))),
        }
    }

    fn invalidate_stream(&mut self) {
        self.stream = None;
        self.framer.reset();
        self.last_receive_at = None;
        self.last_connect_attempt = None;
    }

    fn note_bytes(&mut self, bytes: usize) {
        self.window_bytes += bytes;
        let elapsed = self.window_started.elapsed();
        if elapsed >= Duration::from_secs(2) {
            self.goodput_kbps = (self.window_bytes as f64 * 8.0) / elapsed.as_secs_f64() / 1000.0;
            self.window_bytes = 0;
            self.window_started = Instant::now();
        }
    }
}

impl Transport for BtRelayTransport {
    fn communication_type(&self) -> CommType {
        CommType::Bluetooth
    }

    fn send(&mut self, frame: &[u8]) -> Result<(), BackendError> {
        if frame.len() > MAX_FRAME_BYTES {
            return Err(BackendError::FrameTooLarge {
                size: frame.len(),
                maximum: MAX_FRAME_BYTES,
            });
        }
        if !self.ensure_stream()? {
            return Err(BackendError::Io(io::Error::from(io::ErrorKind::WouldBlock)));
        }
        if self
            .last_receive_at
            .is_some_and(|received| received.elapsed() > Duration::from_secs(6))
        {
            self.invalidate_stream();
            return Err(BackendError::Io(io::Error::from(io::ErrorKind::WouldBlock)));
        }
        let Some(stream) = self.stream.as_mut() else {
            return Err(BackendError::Io(io::Error::from(io::ErrorKind::WouldBlock)));
        };
        if let Err(error) = framing::write_frame::<UnixStream>(stream, frame) {
            self.invalidate_stream();
            return Err(BackendError::Io(io::Error::new(
                io::ErrorKind::WouldBlock,
                error,
            )));
        }
        self.note_bytes(frame.len() + framing::LENGTH_PREFIX_BYTES);
        Ok(())
    }

    fn receive(&mut self) -> Result<Vec<u8>, BackendError> {
        if !self.ensure_stream()? {
            return Err(BackendError::Io(io::Error::from(io::ErrorKind::WouldBlock)));
        }
        let max_frame_bytes = MAX_FRAME_BYTES;
        let stream = self
            .stream
            .as_mut()
            .expect("the stream presence was checked above");
        let read_result = framing::read_frame(stream, &mut self.framer, max_frame_bytes);
        match read_result {
            Ok(Some(frame)) => {
                self.last_receive_at = Some(Instant::now());
                self.note_bytes(frame.len() + framing::LENGTH_PREFIX_BYTES);
                Ok(frame)
            }
            Ok(None) => Err(BackendError::Io(io::Error::from(io::ErrorKind::WouldBlock))),
            Err(error) => {
                self.invalidate_stream();
                Err(BackendError::Io(io::Error::new(
                    io::ErrorKind::WouldBlock,
                    error,
                )))
            }
        }
    }

    fn link_metrics(&self) -> LinkMetrics {
        LinkMetrics {
            // RFCOMM has no RTT probe here; goodput is the meaningful signal.
            round_trip_ms: 0.0,
            jitter_ms: 0.0,
            goodput_kbps: self.goodput_kbps,
            loss_permille: 0.0,
            frames_sent: 0,
            frames_failed: 0,
            age_ms: 0.0,
        }
    }
}
