//! Bluetooth transport for Windows: an RFCOMM (SPP) client socket over the
//! Bluetooth BTH protocol family.
//!
//! Windows resolves the Serial Port Profile service automatically when an
//! `AF_BTH` stream socket is connected with the SPP service-class GUID filled
//! into `SOCKADDR_BTH`, so no manual SDP query is required. The peer is
//! expected to be the Android side's
//! `listenUsingRfcommWithServiceRecord` (or insecure variant) server.
//!
//! Winsock is bound here directly (`ws2bth.h`) rather than through a
//! generated metadata crate: the AF_BTH structures are not part of the
//! standard metadata surface. `SOCKADDR_BTH` in the SDK is declared between
//! `pshpack1.h` and `poppack.h`, so the binding below is `repr(C, packed)`:
//! 2-byte `addressFamily` at offset 0, an unaligned 8-byte `btAddr` at 2,
//! the 16-byte service-class GUID at 10, and a 4-byte `port` at 26 —
//! 30 bytes total. A default-aligned Rust `repr(C)` copy would float
//! `btAddr` to offset 8 and `connect` would hand the Bluetooth provider
//! scrambled bytes.
//!
//! The link is reliable and ordered (RFCOMM), so the shared length-prefixed
//! framing applies and no ACK layer is needed.

use std::io::{self, Read, Write};
use std::sync::mpsc::{self, Receiver, TryRecvError};
use std::time::{Duration, Instant};

use crate::{BackendError, CommType, LinkMetrics};

use super::Transport;
use super::framing::{self, StreamFramer};

const AF_BTH: i32 = 32;
const SOCK_STREAM: i32 = 1;
const BTHPROTO_RFCOMM: i32 = 3;
const SOL_SOCKET: i32 = 0xFFFF;
const SO_RCVTIMEO: i32 = 0x1006;
const SO_SNDTIMEO: i32 = 0x1005;
const WSAETIMEDOUT: i32 = 10060;
const INVALID_SOCKET: usize = usize::MAX;
const MAX_FRAME_BYTES: usize = 32 * 1024 * 1024;
const READ_TIMEOUT: Duration = Duration::from_millis(50);
const SEND_TIMEOUT: Duration = Duration::from_millis(2000);

type WinSock = usize;

#[repr(C)]
struct SockAddr {
    family: u16,
    data: [u8; 14],
}

/// Byte-for-byte the SDK's packed `SOCKADDR_BTH` (see module docs): field
/// order and offsets are part of the ABI the Windows Bluetooth provider reads,
/// not Rust's choice. `port = 0` together with the SPP service-class GUID
/// makes the provider resolve the RFCOMM channel through SDP automatically.
#[repr(C, packed)]
#[derive(Clone, Copy, Debug)]
struct SockAddrBth {
    address_type: u16,       // USHORT addressFamily, always AF_BTH (32)
    bt_addr: u64,            // BTH_ADDR: the 48-bit BD_ADDR big-endian in its low bytes
    service_class: [u8; 16], // GUID serviceClassId, laid out GUID-style
    port: u32,               // RFCOMM channel; 0 → SDP lookup of the SPP port
}

unsafe extern "system" {
    fn WSAStartup(version: u16, data: *mut u8) -> i32;
    fn WSAGetLastError() -> i32;
    fn socket(family: i32, type_: i32, protocol: i32) -> WinSock;
    fn connect(socket: WinSock, name: *const SockAddr, name_len: i32) -> i32;
    fn setsockopt(
        socket: WinSock,
        level: i32,
        option_name: i32,
        option_value: *const i8,
        option_length: i32,
    ) -> i32;
    fn recv(socket: WinSock, buffer: *mut i8, length: i32, flags: i32) -> i32;
    fn send(socket: WinSock, buffer: *const i8, length: i32, flags: i32) -> i32;
    fn closesocket(socket: WinSock) -> i32;
}

/// Bluetooth SPP service class GUID `{00001101-0000-1000-8000-00805F9B34FB}`
/// as stored in the `GUID serviceClassId` at byte offset 10 of
/// `SOCKADDR_BTH`: the first three GUID fields little-endian, the trailing
/// eight bytes as written.
const SPP_SERVICE_CLASS: [u8; 16] = [
    0x01, 0x11, 0x00, 0x00, // Data1 = 0x00001101 little-endian
    0x00, 0x00, // Data2 = 0x0000 little-endian
    0x00, 0x00, // Data3 = 0x0000 little-endian
    0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB, // Data4 as-is
];

/// A minimal Bluetooth address: a 6-byte BD_ADDR with text parsing, so the
/// transport needs no external crate for this one job.
#[derive(Clone, Copy, PartialEq, Eq)]
pub struct MacAddr([u8; 6]);

impl MacAddr {
    pub fn octets(&self) -> [u8; 6] {
        self.0
    }
}

impl std::fmt::Display for MacAddr {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let [a, b, c, d, e, f] = self.0;
        write!(formatter, "{a:02X}:{b:02X}:{c:02X}:{d:02X}:{e:02X}:{f:02X}")
    }
}

impl std::str::FromStr for MacAddr {
    type Err = ();

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        let parts: Vec<&str> = text
            .trim()
            .split(|separator| separator == ':' || separator == '-')
            .collect();
        if parts.len() != 6 {
            return Err(());
        }
        let mut octets = [0_u8; 6];
        for (slot, part) in octets.iter_mut().zip(parts) {
            *slot = u8::from_str_radix(part, 16).map_err(|_| ())?;
        }
        Ok(Self(octets))
    }
}

impl SockAddrBth {
    fn rfcomm_spp(mac: &MacAddr) -> Self {
        let [b0, b1, b2, b3, b4, b5] = mac.octets();
        // BTH_ADDR carries the 48-bit BD_ADDR big-endian in its low 6 bytes.
        let bt_addr = ((b0 as u64) << 40)
            | ((b1 as u64) << 32)
            | ((b2 as u64) << 24)
            | ((b3 as u64) << 16)
            | ((b4 as u64) << 8)
            | (b5 as u64);
        Self {
            address_type: AF_BTH as u16,
            bt_addr,
            service_class: SPP_SERVICE_CLASS,
            port: 0,
        }
    }
}

fn ensure_wsa_started() -> Result<(), BackendError> {
    static START: std::sync::OnceLock<Result<(), String>> = std::sync::OnceLock::new();
    START
        .get_or_init(|| {
            // WSADATA for v2.2 is 400 bytes documented; 512 leaves margin and
            // the contents are never read.
            let mut data = [0_u8; 512];
            let result = unsafe { WSAStartup(0x0202, data.as_mut_ptr()) };
            if result != 0 {
                Err(format!("WSAStartup failed with code {result}"))
            } else {
                Ok(())
            }
        })
        .clone()
        .map_err(BackendError::Configuration)
}

/// A raw RFCOMM socket exposing `Read`/`Write` so it plugs into the shared
/// stream framing helpers.
struct RfcommSocket(WinSock);

impl Drop for RfcommSocket {
    fn drop(&mut self) {
        if self.0 != INVALID_SOCKET {
            unsafe {
                let _ = closesocket(self.0);
            }
        }
    }
}

impl Read for RfcommSocket {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let result = unsafe { recv(self.0, buf.as_mut_ptr().cast(), buf.len() as i32, 0) };
        if result > 0 {
            return Ok(result as usize);
        }
        if result == 0 {
            // Orderly shutdown by the peer; framing treats Ok(0) as EOF.
            return Ok(0);
        }
        let code = unsafe { WSAGetLastError() };
        if code == WSAETIMEDOUT {
            return Err(io::Error::from(io::ErrorKind::TimedOut));
        }
        // Anything else (reset, host down) surfaces as a hard error: framing
        // turns it into a disconnect, the stream is dropped, and the next
        // poll retries the connection.
        Err(io::Error::other(format!(
            "rfcomm recv failed with code {code}"
        )))
    }
}

impl Write for RfcommSocket {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let result = unsafe { send(self.0, buf.as_ptr().cast(), buf.len() as i32, 0) };
        if result >= 0 {
            return Ok(result as usize);
        }
        let code = unsafe { WSAGetLastError() };
        if code == WSAETIMEDOUT {
            return Err(io::Error::from(io::ErrorKind::TimedOut));
        }
        Err(io::Error::other(format!(
            "rfcomm send failed with code {code}"
        )))
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

fn parse_mac(text: &str) -> Result<MacAddr, BackendError> {
    text.trim()
        .parse::<MacAddr>()
        .map_err(|_| BackendError::Configuration(format!("invalid Bluetooth MAC address {text:?}")))
}

pub struct BtRfcommTransport {
    address: SockAddrBth,
    stream: Option<RfcommSocket>,
    pending_connect: Option<Receiver<Result<RfcommSocket, String>>>,
    framer: StreamFramer,
    last_receive_at: Option<Instant>,
    last_connect_attempt: Option<Instant>,
    connect_retry_delay: Duration,
    window_started: Instant,
    window_bytes: usize,
    goodput_kbps: f64,
}

impl BtRfcommTransport {
    /// `address` is the peer's Bluetooth MAC, e.g. `"98:FA:DB:12:34:56"`.
    pub fn new(address: &str) -> Result<Self, BackendError> {
        ensure_wsa_started()?;
        let mac = parse_mac(address)?;
        Ok(Self {
            address: SockAddrBth::rfcomm_spp(&mac),
            stream: None,
            pending_connect: None,
            framer: StreamFramer::new(),
            last_receive_at: None,
            last_connect_attempt: None,
            connect_retry_delay: Duration::from_millis(700),
            window_started: Instant::now(),
            window_bytes: 0,
            goodput_kbps: 0.0,
        })
    }

    fn connect_socket(address: SockAddrBth) -> Result<RfcommSocket, String> {
        let handle = unsafe { socket(AF_BTH, SOCK_STREAM, BTHPROTO_RFCOMM) };
        if handle == INVALID_SOCKET {
            let code = unsafe { WSAGetLastError() };
            return Err(format!(
                "cannot create an RFCOMM socket (winsock code {code}); is a Bluetooth adapter available?"
            ));
        }
        let receive_timeout = READ_TIMEOUT.as_millis().min(i32::MAX as u128) as i32;
        let send_timeout = SEND_TIMEOUT.as_millis().min(i32::MAX as u128) as i32;
        unsafe {
            let _ = setsockopt(
                handle,
                SOL_SOCKET,
                SO_RCVTIMEO,
                std::ptr::addr_of!(receive_timeout).cast(),
                std::mem::size_of::<i32>() as i32,
            );
            let _ = setsockopt(
                handle,
                SOL_SOCKET,
                SO_SNDTIMEO,
                std::ptr::addr_of!(send_timeout).cast(),
                std::mem::size_of::<i32>() as i32,
            );
        }
        let result = unsafe {
            connect(
                handle,
                std::ptr::addr_of!(address).cast::<SockAddr>(),
                std::mem::size_of::<SockAddrBth>() as i32,
            )
        };
        if result != 0 {
            let code = unsafe { WSAGetLastError() };
            unsafe {
                let _ = closesocket(handle);
            }
            return Err(format!("RFCOMM connect failed with winsock code {code}"));
        }
        Ok(RfcommSocket(handle))
    }

    fn start_connect(&mut self) {
        let address = self.address;
        let (sender, receiver) = mpsc::channel();
        self.pending_connect = Some(receiver);
        std::thread::spawn(move || {
            let _ = sender.send(Self::connect_socket(address));
        });
    }

    fn ensure_stream(&mut self) -> Result<bool, BackendError> {
        if self.stream.is_some() {
            return Ok(true);
        }
        if let Some(pending) = self.pending_connect.take() {
            match pending.try_recv() {
                Ok(Ok(socket)) => {
                    self.framer.reset();
                    self.last_receive_at = None;
                    self.stream = Some(socket);
                    return Ok(true);
                }
                Ok(Err(_)) | Err(TryRecvError::Disconnected) => {
                    self.last_connect_attempt = Some(Instant::now());
                    return Ok(false);
                }
                Err(TryRecvError::Empty) => {
                    self.pending_connect = Some(pending);
                    return Ok(false);
                }
            }
        }
        if self
            .last_connect_attempt
            .is_some_and(|attempted| attempted.elapsed() < self.connect_retry_delay)
        {
            return Ok(false);
        }
        self.last_connect_attempt = Some(Instant::now());
        self.start_connect();
        Ok(false)
    }

    fn invalidate_stream(&mut self) {
        self.stream = None;
        self.pending_connect = None;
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

impl Transport for BtRfcommTransport {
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
        if let Err(error) = framing::write_frame(stream, frame) {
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
        let stream = self
            .stream
            .as_mut()
            .expect("the stream presence was checked above");
        match framing::read_frame(stream, &mut self.framer, MAX_FRAME_BYTES) {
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_colon_and_dash_mac_addresses() {
        assert_eq!(
            parse_mac("98:fa:db:12:34:56").unwrap().octets(),
            [0x98, 0xFA, 0xDB, 0x12, 0x34, 0x56]
        );
        assert_eq!(
            parse_mac("98-FA-DB-12-34-56").unwrap().octets(),
            [0x98, 0xFA, 0xDB, 0x12, 0x34, 0x56]
        );
        assert!(parse_mac("not-a-mac").is_err());
    }

    #[test]
    fn rfcomm_address_matches_bth_layout() {
        let mac: MacAddr = "98:FA:DB:12:34:56".parse().unwrap();
        let address = SockAddrBth::rfcomm_spp(&mac);
        // Assert the raw byte image, not the fields: the struct is packed,
        // taking references to its fields is rejected, and the bytes are
        // exactly what `connect` hands the Windows Bluetooth provider.
        let bytes: [u8; 30] =
            unsafe { std::ptr::read_unaligned(std::ptr::addr_of!(address).cast::<[u8; 30]>()) };
        assert_eq!(
            std::mem::size_of::<SockAddrBth>(),
            30,
            "ws2bth.h declares SOCKADDR_BTH under pshpack1 (pack=1)"
        );
        assert_eq!(&bytes[0..2], &[0x20, 0x00], "addressFamily = AF_BTH LE");
        assert_eq!(
            &bytes[2..10],
            &[0x56, 0x34, 0x12, 0xDB, 0xFA, 0x98, 0x00, 0x00],
            "btAddr unaligned at offset 2: BD_ADDR big-endian in the low 48 bits"
        );
        assert_eq!(
            &bytes[10..26],
            &SPP_SERVICE_CLASS,
            "serviceClassId GUID at offset 10"
        );
        assert_eq!(
            &bytes[26..30],
            &[0, 0, 0, 0],
            "port 0 → SDP-resolved SPP RFCOMM channel"
        );
    }
}
