//! H.264 video path: a compact "MVID" frame format plus OpenH264
//! encode/decode helpers that turn captured JPEG stills into an encoded
//! video stream (and back into RGBA pixels for display).
//!
//! Wire format of one video frame (the bytes handed to `Watcher::transmit`):
//!
//! ```text
//! offset  size  field
//! 0       4     magic "MVID"
//! 4       1     format version (1)
//! 5       1     flags (bit 0: frame starts with SPS/PPS or an IDR slice)
//! 6       4     sequence number, big-endian, increments per emitted frame
//! 10      4     presentation timestamp in milliseconds, big-endian
//! 14      4     access-unit length in bytes, big-endian
//! 18..20  0     reserved padding so the AU starts at a round offset
//! 20      n     Annex-B access unit (start codes included)
//! ```
//!
//! Legacy still frames (JPEG, magic `FF D8`) keep flowing over the same
//! transports; [`is_jpeg_frame`] and [`is_video_frame`] let both receivers
//! tell the two apart and stay compatible with older sessions.

use std::time::Instant;

use image::imageops::FilterType;
use openh264::decoder::Decoder;
use openh264::encoder::{
    BitRate, Encoder, EncoderConfig, FrameRate, IntraFramePeriod, Profile, RateControlMode,
};
use openh264::formats::{RgbaSliceU8, YUVBuffer, YUVSource};
use openh264::{OpenH264API, Timestamp};

pub const VIDEO_MAGIC: [u8; 4] = *b"MVID";
pub const VIDEO_HEADER_BYTES: usize = 20;
pub const VIDEO_VERSION: u8 = 1;
pub const VIDEO_FLAG_KEYFRAME: u8 = 0x01;

/// True when the frame starts with an Annex-B JPEG SOI marker.
pub fn is_jpeg_frame(frame: &[u8]) -> bool {
    frame.len() > 2 && frame[0] == 0xFF && frame[1] == 0xD8
}

/// True when the frame carries the MVID video header.
pub fn is_video_frame(frame: &[u8]) -> bool {
    frame.len() >= VIDEO_HEADER_BYTES && frame[..4] == VIDEO_MAGIC
}

/// Borrowed view of one parsed [`VIDEO_MAGIC`] frame.
#[derive(Debug)]
pub struct VideoPacket<'a> {
    pub keyframe: bool,
    pub seq: u32,
    pub pts_ms: u32,
    pub access_unit: &'a [u8],
}

/// Parses one MVID frame produced by [`VideoEncoder::encode_jpeg`].
pub fn parse_video_frame(frame: &[u8]) -> Result<VideoPacket<'_>, String> {
    if frame.len() < VIDEO_HEADER_BYTES {
        return Err("video frame is shorter than the MVID header".to_owned());
    }
    if frame[..4] != VIDEO_MAGIC {
        return Err("video frame is missing the MVID magic".to_owned());
    }
    if frame[4] != VIDEO_VERSION {
        return Err(format!(
            "unsupported MVID version {} (expected {VIDEO_VERSION})",
            frame[4]
        ));
    }
    let flags = frame[5];
    let seq = u32::from_be_bytes([frame[6], frame[7], frame[8], frame[9]]);
    let pts_ms = u32::from_be_bytes([frame[10], frame[11], frame[12], frame[13]]);
    let au_len = u32::from_be_bytes([frame[14], frame[15], frame[16], frame[17]]) as usize;
    let access_unit = match frame.get(VIDEO_HEADER_BYTES..VIDEO_HEADER_BYTES + au_len) {
        Some(unit) => unit,
        None => {
            return Err(format!(
                "MVID frame announces {au_len} access-unit bytes but only {} are present",
                frame.len().saturating_sub(VIDEO_HEADER_BYTES)
            ));
        }
    };
    Ok(VideoPacket {
        keyframe: flags & VIDEO_FLAG_KEYFRAME != 0,
        seq,
        pts_ms,
        access_unit,
    })
}

/// Encoder parameters that can be swapped at runtime by rebuilding the
/// encoder ([`VideoEncoder::apply_profile`]).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct EncoderSettings {
    pub bitrate_kbps: u32,
    pub fps: u32,
    pub gop_frames: u32,
}

fn build_encoder(settings: EncoderSettings) -> Result<Encoder, String> {
    let config = EncoderConfig::new()
        .bitrate(BitRate::from_bps(
            settings.bitrate_kbps.saturating_mul(1000).max(50_000),
        ))
        .max_frame_rate(FrameRate::from_hz(settings.fps.clamp(1, 60) as f32))
        .rate_control_mode(RateControlMode::Bitrate)
        .skip_frames(true)
        .profile(Profile::Baseline)
        .intra_frame_period(IntraFramePeriod::from_num_frames(
            settings.gop_frames.max(1),
        ));
    Encoder::with_api_config(OpenH264API::from_source(), config)
        .map_err(|error| format!("cannot create the H.264 encoder: {error}"))
}

/// Turns captured JPEG stills into an MVID H.264 stream.
///
/// The encode size follows the captured frames: it never upscales, only
/// scales down to stay inside the session bounds (`max_width`/`max_height`)
/// which a policy switch can retune via [`VideoEncoder::apply_profile`].
pub struct VideoEncoder {
    encoder: Encoder,
    settings: EncoderSettings,
    max_width: u32,
    max_height: u32,
    input_dimensions: Option<(u32, u32)>,
    encoded_dimensions: Option<(u32, u32)>,
    session_started: Instant,
    next_seq: u32,
    force_idr: bool,
}

impl VideoEncoder {
    pub fn new(settings: EncoderSettings, max_width: u32, max_height: u32) -> Result<Self, String> {
        Ok(Self {
            encoder: build_encoder(settings)?,
            settings,
            max_width: max_width.max(16),
            max_height: max_height.max(16),
            input_dimensions: None,
            encoded_dimensions: None,
            session_started: Instant::now(),
            next_seq: 0,
            force_idr: true,
        })
    }

    pub fn settings(&self) -> EncoderSettings {
        self.settings
    }

    pub fn encoded_dimensions(&self) -> Option<(u32, u32)> {
        self.encoded_dimensions
    }

    /// Rebuilds the encoder with new rate-control parameters and size caps,
    /// and starts the next frame with an IDR so the peer can switch without
    /// artifacts. The frame size is re-picked on the next `encode_jpeg`.
    pub fn apply_profile(
        &mut self,
        settings: EncoderSettings,
        max_width: u32,
        max_height: u32,
    ) -> Result<(), String> {
        let caps_changed = max_width != self.max_width || max_height != self.max_height;
        if settings == self.settings && !caps_changed {
            return Ok(());
        }
        if settings != self.settings {
            self.encoder = build_encoder(settings)?;
            self.settings = settings;
        }
        self.max_width = max_width.max(16);
        self.max_height = max_height.max(16);
        self.encoded_dimensions = None;
        self.force_idr = true;
        Ok(())
    }

    /// Forces the next emitted frame to be an IDR (after a transport switch
    /// or when the receiver reports corruption).
    pub fn request_keyframe(&mut self) {
        self.force_idr = true;
    }

    /// Decodes one captured JPEG, scales it to the session size, encodes it
    /// as H.264 and returns a complete MVID frame. `Ok(None)` means the rate
    /// controller skipped this frame (band cap); the caller sends nothing.
    pub fn encode_jpeg(&mut self, jpeg: &[u8]) -> Result<Option<Vec<u8>>, String> {
        if jpeg.is_empty() {
            return Err("cannot encode an empty JPEG frame".to_owned());
        }
        let decoded = image::load_from_memory(jpeg)
            .map_err(|error| format!("cannot decode the captured JPEG: {error}"))?;
        let rgba = decoded.to_rgba8();
        let source_width = rgba.width();
        let source_height = rgba.height();

        if self.encoded_dimensions.is_none()
            || self.input_dimensions != Some((source_width, source_height))
        {
            // (Re)pick the encode size whenever the capture size changes or
            // a profile switch cleared it.
            let (width, height) =
                fit_within(source_width, source_height, self.max_width, self.max_height);
            self.encoded_dimensions = Some((width, height));
            self.input_dimensions = Some((source_width, source_height));
        }
        let (target_width, target_height) = self
            .encoded_dimensions
            .ok_or_else(|| "the encoder has no active frame size".to_owned())?;

        let scaled;
        let pixels = if source_width == target_width && source_height == target_height {
            &rgba
        } else {
            scaled =
                image::imageops::resize(&rgba, target_width, target_height, FilterType::Triangle);
            &scaled
        };

        let yuv = YUVBuffer::from_rgba8_source(RgbaSliceU8::new(
            pixels.as_raw(),
            (target_width as usize, target_height as usize),
        ));

        if self.force_idr {
            self.encoder.force_intra_frame();
            self.force_idr = false;
        }

        let pts_ms = self.session_started.elapsed().as_millis() as u32;
        let bitstream = self
            .encoder
            .encode_at(&yuv, Timestamp::from_millis(u64::from(pts_ms)))
            .map_err(|error| format!("H.264 encode failed: {error}"))?;
        let access_unit = bitstream.to_vec();
        if access_unit.is_empty() {
            return Ok(None);
        }

        let keyframe = contains_keyframe_nal(&access_unit);
        let seq = self.next_seq;
        self.next_seq = self.next_seq.wrapping_add(1);

        let mut frame = Vec::with_capacity(VIDEO_HEADER_BYTES + access_unit.len());
        frame.extend_from_slice(&VIDEO_MAGIC);
        frame.push(VIDEO_VERSION);
        frame.push(if keyframe { VIDEO_FLAG_KEYFRAME } else { 0 });
        frame.extend_from_slice(&seq.to_be_bytes());
        frame.extend_from_slice(&pts_ms.to_be_bytes());
        frame.extend_from_slice(&(access_unit.len() as u32).to_be_bytes());
        frame.resize(VIDEO_HEADER_BYTES, 0);
        frame.extend_from_slice(&access_unit);
        Ok(Some(frame))
    }
}

/// Picks an even, never-upscaled frame size inside the given bounds.
fn fit_within(width: u32, height: u32, max_width: u32, max_height: u32) -> (u32, u32) {
    // Preserve aspect ratio while respecting both caps.
    let mut width = width;
    let mut height = height;
    if width > max_width {
        height = ((height as f64 * max_width as f64) / width as f64).round() as u32;
        width = max_width;
    }
    if height > max_height {
        width = ((width as f64 * max_height as f64) / height.max(1) as f64).round() as u32;
        height = max_height;
    }
    // H.264 needs even dimensions; floor and keep under the caps.
    let even = |value: u32, cap: u32| ((value.min(cap) / 2) * 2).max(2);
    (even(width, max_width), even(height, max_height))
}

/// True when the Annex-B unit carries an SPS (7) or IDR (5) NAL header,
/// meaning a decoder can start from it after a join or a link switch.
fn contains_keyframe_nal(access_unit: &[u8]) -> bool {
    let mut index = 0;
    while index + 3 < access_unit.len() {
        let four_byte_code = access_unit[index] == 0
            && access_unit[index + 1] == 0
            && access_unit[index + 2] == 0
            && access_unit[index + 3] == 1;
        let three_byte_code =
            access_unit[index] == 0 && access_unit[index + 1] == 0 && access_unit[index + 2] == 1;
        if four_byte_code || three_byte_code {
            let nal_header_offset = index + if four_byte_code { 4 } else { 3 };
            if let Some(header_byte) = access_unit.get(nal_header_offset) {
                let nal_type = header_byte & 0x1F;
                if nal_type == 5 || nal_type == 7 {
                    return true;
                }
            }
            index = nal_header_offset;
        } else {
            index += 1;
        }
    }
    false
}

/// One RGBA frame decoded for display.
#[derive(Debug)]
pub struct DecodedFrame {
    pub width: usize,
    pub height: usize,
    pub pts_ms: u32,
    pub keyframe: bool,
    pub seq: u32,
    pub rgba: Vec<u8>,
}

/// Turns MVID frames back into RGBA pixels via the OpenH264 software
/// decoder. On decode errors the caller should [`VideoDecoder::reset`].
pub struct VideoDecoder {
    decoder: Decoder,
    /// True once at least one keyframe has been fed to this decoder.
    /// Delta frames arriving before that point are dropped (cold join).
    primed: bool,
    /// Sequence number of the last frame accepted by this decoder; used
    /// to spot holes left by lossy links (see [`VideoDecoder::decode`]).
    last_seq: Option<u32>,
}

impl VideoDecoder {
    pub fn new() -> Result<Self, String> {
        Decoder::new()
            .map(Self::with_decoder)
            .map_err(|error| format!("cannot create the H.264 decoder: {error}"))
    }

    fn with_decoder(decoder: Decoder) -> Self {
        Self {
            decoder,
            primed: false,
            last_seq: None,
        }
    }

    /// Drops all decoder state (used when the encoder signaled a new
    /// sequence after a switch or an error).
    pub fn reset(&mut self) -> Result<(), String> {
        self.decoder =
            Decoder::new().map_err(|error| format!("cannot rebuild the H.264 decoder: {error}"))?;
        self.primed = false;
        self.last_seq = None;
        Ok(())
    }

    /// `Ok(None)` means nothing was displayed for this call — the decoder
    /// buffered the unit, or a delta frame was dropped because this side
    /// joined mid-stream or the link lost its predecessor. Keep feeding;
    /// the picture restarts at the next keyframe (at most one GOP away).
    /// `Err` means corrupt input; the decoder is rebuilt automatically, so
    /// the next keyframe restarts the picture with no manual reset.
    pub fn decode(&mut self, frame: &[u8]) -> Result<Option<DecodedFrame>, String> {
        let packet = parse_video_frame(frame)?;
        if packet.access_unit.is_empty() {
            return Ok(None);
        }
        if !self.primed && !packet.keyframe {
            // A receiver that starts after the transmitter has already
            // begun has no reference frame: decoding a delta into an empty
            // reference list paints gray garbage until the next IDR
            // arrives. Drop it instead — the encoder emits a keyframe at
            // session start, at every handover, and every GOP (~2 s).
            return Ok(None);
        }
        if !packet.keyframe {
            if let Some(last) = self.last_seq {
                // Keyframes are self-contained and always accepted; for
                // deltas the MVID sequence number exposes holes from lossy
                // links. openh264 would happily decode a delta against the
                // wrong reference and paint artifacts that linger until
                // the next IDR, so drop it and wait for that IDR instead.
                let step = packet.seq.wrapping_sub(last);
                if step > 1 && step < 0x8000_0000 {
                    self.primed = false;
                    return Ok(None);
                }
                if step != 1 {
                    // Duplicate or late copy of an already-decoded frame.
                    return Ok(None);
                }
            }
        }
        let picture = match self.decoder.decode(packet.access_unit) {
            Ok(Some(picture)) => picture,
            Ok(None) => {
                if packet.keyframe {
                    // The keyframe is inside the decoder; later deltas
                    // must be allowed to reach it.
                    self.primed = true;
                }
                self.last_seq = Some(packet.seq);
                return Ok(None);
            }
            Err(error) => {
                // Best recovery is a fresh decoder waiting for the next
                // keyframe, so do the reset the caller would otherwise
                // have to remember to do.
                if let Err(reset_error) = self.reset() {
                    self.primed = false;
                    self.last_seq = None;
                    return Err(format!("H.264 decode failed: {error}; {reset_error}"));
                }
                return Err(format!(
                    "H.264 decode failed: {error} (decoder reset; the picture restarts at the next keyframe)"
                ));
            }
        };
        self.primed = true;
        self.last_seq = Some(packet.seq);
        let (width, height) = picture.dimensions();
        let mut rgba = vec![0; width * height * 4];
        picture.write_rgba8(&mut rgba);
        Ok(Some(DecodedFrame {
            width,
            height,
            pts_ms: packet.pts_ms,
            keyframe: packet.keyframe,
            seq: packet.seq,
            rgba,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn synthetic_jpeg(width: u32, height: u32, offset: u8) -> Vec<u8> {
        let mut pixels = vec![0_u8; (width * height * 3) as usize];
        for (index, byte) in pixels.iter_mut().enumerate() {
            *byte = (index as u32 * 7 + offset as u32) as u8;
        }
        let mut encoded = Vec::new();
        {
            let mut encoder = image::codecs::jpeg::JpegEncoder::new_with_quality(&mut encoded, 85);
            encoder
                .encode(&pixels, width, height, image::ExtendedColorType::Rgb8)
                .expect("test JPEG encodes");
        }
        encoded
    }

    #[test]
    fn mvid_header_round_trips() {
        let payload = [0_u8, 0, 0, 1, 0x65, 9, 9, 9];
        let mut frame = Vec::new();
        frame.extend_from_slice(&VIDEO_MAGIC);
        frame.push(VIDEO_VERSION);
        frame.push(VIDEO_FLAG_KEYFRAME);
        frame.extend_from_slice(&12_u32.to_be_bytes());
        frame.extend_from_slice(&3456_u32.to_be_bytes());
        frame.extend_from_slice(&(payload.len() as u32).to_be_bytes());
        frame.resize(VIDEO_HEADER_BYTES, 0);
        frame.extend_from_slice(&payload);

        let packet = parse_video_frame(&frame).expect("header parses");
        assert!(packet.keyframe);
        assert_eq!(packet.seq, 12);
        assert_eq!(packet.pts_ms, 3456);
        assert_eq!(packet.access_unit, payload.as_slice());
        assert!(is_video_frame(&frame));
        assert!(!is_jpeg_frame(&frame));
    }

    #[test]
    fn jpeg_frames_are_recognised_as_legacy_stills() {
        let jpeg = synthetic_jpeg(64, 48, 3);
        assert!(is_jpeg_frame(&jpeg));
        assert!(!is_video_frame(&jpeg));
    }

    #[test]
    fn encode_decode_round_trip_keeps_dimensions() {
        let settings = EncoderSettings {
            bitrate_kbps: 800,
            fps: 15,
            gop_frames: 30,
        };
        let mut encoder = VideoEncoder::new(settings, 1280, 720).expect("encoder builds");
        let mut decoder = VideoDecoder::new().expect("decoder builds");

        let first = encoder
            .encode_jpeg(&synthetic_jpeg(640, 480, 0))
            .expect("first frame encodes")
            .expect("first frame is not skipped");
        assert!(is_video_frame(&first));
        assert_eq!(encoder.encoded_dimensions(), Some((640, 480)));

        let decoded = decoder
            .decode(&first)
            .expect("first frame decodes")
            .expect("first frame yields a picture");
        assert_eq!(decoded.width, 640);
        assert_eq!(decoded.height, 480);
        assert_eq!(decoded.rgba.len(), 640 * 480 * 4);

        let second = encoder
            .encode_jpeg(&synthetic_jpeg(640, 480, 40))
            .expect("second frame encodes");
        if let Some(second) = second {
            let decoded = decoder
                .decode(&second)
                .expect("second frame decodes")
                .expect("second frame yields a picture");
            assert_eq!(decoded.width, 640);
        }
    }

    #[test]
    fn cold_join_drops_delta_frames_until_the_first_keyframe() {
        let mut encoder = VideoEncoder::new(
            EncoderSettings {
                bitrate_kbps: 800,
                fps: 15,
                gop_frames: 2,
            },
            640,
            480,
        )
        .expect("encoder builds");

        // Collect one delta frame and the first keyframe after it from a
        // gop-2 stream (skip_frames can swallow identical inputs, so the
        // scan is content-driven, not index-driven).
        let mut delta: Option<Vec<u8>> = None;
        let mut key_after_delta: Option<Vec<u8>> = None;
        for step in 1_u32..=16 {
            let frame = encoder
                .encode_jpeg(&synthetic_jpeg(640, 480, (step * 31) as u8))
                .expect("frame encodes");
            let Some(frame) = frame else { continue };
            let parsed = parse_video_frame(&frame).expect("mvid frame");
            if parsed.keyframe {
                if delta.is_some() {
                    key_after_delta = Some(frame);
                    break;
                }
            } else {
                delta.get_or_insert(frame);
            }
        }
        let delta = delta.expect("a gop-2 stream contains delta frames");
        let key = key_after_delta.expect("a gop-2 stream repeats keyframes");

        let mut decoder = VideoDecoder::new().expect("decoder builds");
        // Receiver joins mid-stream: the delta must be dropped quietly…
        assert!(
            decoder
                .decode(&delta)
                .expect("a cold delta is dropped, not an error")
                .is_none()
        );
        // …and the first keyframe must produce the picture.
        let picture = decoder
            .decode(&key)
            .expect("the keyframe decodes")
            .expect("the keyframe yields a picture");
        assert_eq!(picture.width, 640);
        assert_eq!(picture.height, 480);
        assert!(picture.keyframe);

        // Once primed, the stream flows through again.
        let mut flowing = false;
        for step in 17_u32..=32 {
            let frame = encoder
                .encode_jpeg(&synthetic_jpeg(640, 480, (step * 31) as u8))
                .expect("frame encodes");
            let Some(frame) = frame else { continue };
            if decoder
                .decode(&frame)
                .expect("no cold-join errors once primed")
                .is_some()
            {
                flowing = true;
                break;
            }
        }
        assert!(flowing, "deltas decode once the decoder is primed");
    }

    #[test]
    fn delta_frames_after_a_stream_gap_wait_for_the_next_keyframe() {
        let mut encoder = VideoEncoder::new(
            EncoderSettings {
                bitrate_kbps: 800,
                fps: 15,
                gop_frames: 2,
            },
            640,
            480,
        )
        .expect("encoder builds");

        let mut key1: Option<Vec<u8>> = None;
        let mut delta1: Option<Vec<u8>> = None;
        let mut key2: Option<Vec<u8>> = None;
        for step in 0_u32..=16 {
            let frame = encoder
                .encode_jpeg(&synthetic_jpeg(640, 480, (step * 31) as u8))
                .expect("frame encodes");
            let Some(frame) = frame else { continue };
            let parsed = parse_video_frame(&frame).expect("mvid frame");
            if parsed.keyframe {
                if delta1.is_some() {
                    key2 = Some(frame);
                    break;
                }
                key1.get_or_insert(frame);
            } else {
                delta1.get_or_insert(frame);
            }
        }
        let key1 = key1.expect("the stream starts with a keyframe");
        let delta1 = delta1.expect("a gop-2 stream contains delta frames");
        let key2 = key2.expect("a gop-2 stream repeats keyframes");

        // Same payload as delta1 but five sequence numbers late in the
        // future: simulates a delta whose predecessors were lost en route.
        let base_seq = u32::from_be_bytes([delta1[6], delta1[7], delta1[8], delta1[9]]);
        let mut gapped = delta1.clone();
        gapped[6..10].copy_from_slice(&base_seq.wrapping_add(5).to_be_bytes());

        let mut decoder = VideoDecoder::new().expect("decoder builds");
        decoder
            .decode(&key1)
            .expect("keyframe decodes")
            .expect("keyframe yields a picture");
        decoder
            .decode(&delta1)
            .expect("an in-sequence delta is not an error");
        assert!(
            decoder
                .decode(&gapped)
                .expect("a gapped delta is dropped, not an error")
                .is_none(),
            "the gapped delta must not display"
        );
        let picture = decoder
            .decode(&key2)
            .expect("the next keyframe decodes")
            .expect("the next keyframe yields a picture");
        assert!(picture.keyframe);
    }

    #[test]
    fn oversized_capture_is_scaled_down_never_up() {
        // fit_within must keep aspect ratio, floor to even, and never upscale.
        assert_eq!(fit_within(1920, 1080, 1280, 720), (1280, 720));
        assert_eq!(fit_within(640, 480, 1920, 1080), (640, 480));
        assert_eq!(fit_within(1000, 1000, 854, 480), (480, 480));
    }

    #[test]
    fn keyframe_scan_finds_idr_and_sps() {
        let with_sps = [0, 0, 0, 1, 0x67, 0xAA, 0x00, 0, 0, 1, 0x41, 0x23];
        let idr_only = [0, 0, 1, 0x65, 0x88, 0x99];
        let delta_only = [0, 0, 1, 0x41, 0x88, 0x99];
        assert!(contains_keyframe_nal(&with_sps));
        assert!(contains_keyframe_nal(&idr_only));
        assert!(!contains_keyframe_nal(&delta_only));
    }

    #[test]
    fn profile_switch_is_reported_and_applied() {
        let mut encoder = VideoEncoder::new(
            EncoderSettings {
                bitrate_kbps: 1000,
                fps: 15,
                gop_frames: 30,
            },
            1280,
            720,
        )
        .expect("encoder builds");
        encoder
            .apply_profile(
                EncoderSettings {
                    bitrate_kbps: 400,
                    fps: 10,
                    gop_frames: 20,
                },
                854,
                480,
            )
            .expect("profile applies");
        assert_eq!(encoder.settings().bitrate_kbps, 400);
        assert_eq!(encoder.encoded_dimensions(), None);
        // Same settings but smaller caps still count as a change.
        encoder
            .apply_profile(
                EncoderSettings {
                    bitrate_kbps: 400,
                    fps: 10,
                    gop_frames: 20,
                },
                640,
                360,
            )
            .expect("caps-only change applies");
        assert_eq!(encoder.encoded_dimensions(), None);
    }
}
