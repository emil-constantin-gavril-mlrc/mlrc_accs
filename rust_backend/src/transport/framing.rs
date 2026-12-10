//! Shared length-prefixed framing over reliable byte streams.
//!
//! The wire format is the same one the USB tunnel transport uses: a big-endian
//! u32 frame length followed by the raw frame bytes. Reliable, ordered links
//! (TCP, RFCOMM, Unix sockets) need no MAC1/MAA1 acknowledgement layer.
//!
//! `read_frame` never blocks past the stream's configured read timeout and
//! preserves partial frame state across calls, because the FFI worker loop
//! treats only `WouldBlock`/`TimedOut` I/O errors as "keep polling".

use std::io::{self, Read, Write};

use crate::BackendError;

pub const LENGTH_PREFIX_BYTES: usize = 4;

#[derive(Default)]
pub struct StreamFramer {
    header: [u8; LENGTH_PREFIX_BYTES],
    header_filled: usize,
    frame: Vec<u8>,
    frame_filled: usize,
}

impl StreamFramer {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn reset(&mut self) {
        self.header = [0; LENGTH_PREFIX_BYTES];
        self.header_filled = 0;
        self.frame.clear();
        self.frame_filled = 0;
    }
}

/// Reads one framed frame. `Ok(None)` means the read timed out with partial
/// state preserved; the caller polls again. `Err(BackendError::Transport)`
/// means the stream is broken or desynchronized and must be replaced.
pub fn read_frame<S: Read>(
    stream: &mut S,
    framer: &mut StreamFramer,
    max_frame_bytes: usize,
) -> Result<Option<Vec<u8>>, BackendError> {
    while framer.header_filled < LENGTH_PREFIX_BYTES {
        match stream.read(&mut framer.header[framer.header_filled..LENGTH_PREFIX_BYTES]) {
            Ok(0) => {
                framer.reset();
                return Err(BackendError::Transport(
                    "the stream peer disconnected".to_owned(),
                ));
            }
            Ok(read) => framer.header_filled += read,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(None);
            }
            Err(error) => {
                framer.reset();
                return Err(BackendError::Transport(format!(
                    "the stream read failed: {error}"
                )));
            }
        }
    }

    if framer.frame_filled == 0 {
        let length = u32::from_be_bytes(framer.header) as usize;
        if length == 0 || length > max_frame_bytes {
            framer.reset();
            return Err(BackendError::Transport(format!(
                "the stream peer announced an invalid frame length of {length}"
            )));
        }
        framer.frame.clear();
        framer.frame.resize(length, 0);
    }

    while framer.frame_filled < framer.frame.len() {
        match stream.read(&mut framer.frame[framer.frame_filled..]) {
            Ok(0) => {
                framer.reset();
                return Err(BackendError::Transport(
                    "the stream peer disconnected mid-frame".to_owned(),
                ));
            }
            Ok(read) => framer.frame_filled += read,
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                ) =>
            {
                return Ok(None);
            }
            Err(error) => {
                framer.reset();
                return Err(BackendError::Transport(format!(
                    "the stream read failed mid-frame: {error}"
                )));
            }
        }
    }

    let completed = std::mem::take(&mut framer.frame);
    framer.header = [0; LENGTH_PREFIX_BYTES];
    framer.header_filled = 0;
    framer.frame_filled = 0;
    Ok(Some(completed))
}

pub fn write_frame<S: Write>(stream: &mut S, payload: &[u8]) -> Result<(), io::Error> {
    let prefix = (payload.len() as u32).to_be_bytes();
    stream.write_all(&prefix)?;
    stream.write_all(payload)
}
