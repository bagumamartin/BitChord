//! DSF/DFF DSD decoding to 176.4 kHz float PCM (spec §3.1 extension).
//!
//! Symphonia has no DSD support of any kind, so `.dsf`/`.dff` files are
//! parsed and decoded here, ahead of the symphonia probe (see
//! [`super::SymphoniaDecoder`]). The design mirrors the upstream Android
//! implementation (`playback/dsd/DsdFormat.kt`, `DsdExtractor.kt`,
//! `DsdDecoders.kt` and `cpp/dsd/dsd_decimator.cpp`):
//!
//! * Every supported rate (DSD64…DSD1024) decimates to the same 176.4 kHz,
//!   high enough that the low-pass sits well above the audible band and low
//!   enough for any output device. Downstream stages treat a DSD track like
//!   any other hi-res PCM track.
//! * The decimation low-pass is a Blackman-windowed sinc with its corner at
//!   48 kHz, normalised to unity gain. Everything above it is DSD's
//!   noise-shaped hiss, which climbs steeply past the audible band and would
//!   otherwise alias down into it at 176.4 kHz.
//! * DSF stores each channel in its own 4096-byte block and interleaves the
//!   blocks (and is least-significant-bit first); DFF interleaves byte by
//!   byte, most-significant-bit first. [`DsdDecoder::read_block`] hides the
//!   difference, handing the decimator interleaved MSB-first bytes.
//! * A seek restarts the filter half a filter-length before the target frame
//!   ([`DsdFormat::preroll_byte`]), so the first frame out of a seek is
//!   bit-identical to the same frame in a from-the-start decode.
//!
//! DST-compressed DFF (the lossless compression on some SACD rips) is
//! recognised and refused with a clear error: porting the bundled LGPL
//! reference decoder is a separate piece of work.

use std::io::{Read, Seek, SeekFrom};

use super::DecodeError;

/// What every DSD rate is decimated to.
pub(super) const PCM_RATE: u32 = 176_400;
/// Where the decimation low-pass sits; the pipeline dialog reports it.
pub(super) const CUTOFF_HZ: f64 = 48_000.0;
/// DSF stores each channel in blocks of this many bytes.
const DSF_BLOCK_BYTES: u64 = 4096;
/// Bytes read per DFF block (split across channels).
const DFF_READ_BYTES: u64 = 8192;
/// DSD64 through DSD1024.
const SUPPORTED_RATES: [u32; 5] = [2_822_400, 5_644_800, 11_289_600, 22_579_200, 45_158_400];
/// Bound on header chunks walked before a file is declared malformed.
const MAX_CHUNKS: u32 = 4096;

/// The two DSD containers.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DsdContainer {
    Dsf,
    Dff,
}

/// One DSD stream as its container describes it, and the PCM it decodes to.
#[derive(Debug, Clone)]
pub struct DsdFormat {
    pub container: DsdContainer,
    /// Bits per second per channel (2 822 400 × 2ⁿ).
    pub bit_rate: u32,
    pub channels: usize,
    /// 1-bit samples per channel.
    pub sample_count: u64,
    /// Absolute stream offset of the first audio byte.
    pub data_offset: u64,
    pub data_bytes: u64,
    /// DSF stores bytes least-significant-bit first; DFF is always MSB-first.
    pub lsb_first: bool,
    /// DSF block size per channel; always 4096.
    pub block_bytes: u64,
    /// Location of the container's ID3 metadata, when it has one. Playback
    /// never reads it; the tag reader does.
    pub metadata_range: Option<(u64, u64)>,
}

impl DsdFormat {
    #[allow(clippy::too_many_arguments)]
    fn new(
        container: DsdContainer,
        bit_rate: u32,
        channels: usize,
        sample_count: u64,
        data_offset: u64,
        data_bytes: u64,
        lsb_first: bool,
        block_bytes: u64,
        metadata_range: Option<(u64, u64)>,
    ) -> Result<Self, DecodeError> {
        if !SUPPORTED_RATES.contains(&bit_rate) {
            return Err(DecodeError(format!("unsupported DSD rate {bit_rate}")));
        }
        if !(1..=2).contains(&channels) {
            return Err(DecodeError("use mono or stereo DSD".into()));
        }
        if sample_count == 0 || sample_count > bit_rate as u64 * 86_400 {
            return Err(DecodeError("invalid DSD duration".into()));
        }
        if data_bytes == 0 || data_offset > u64::MAX - data_bytes {
            return Err(DecodeError("invalid DSD data range".into()));
        }
        if block_bytes != DSF_BLOCK_BYTES {
            return Err(DecodeError("unsupported DSF block size".into()));
        }
        Ok(Self {
            container,
            bit_rate,
            channels,
            sample_count,
            data_offset,
            data_bytes,
            lsb_first,
            block_bytes,
            metadata_range,
        })
    }

    /// DSD bits per output PCM frame.
    pub fn decimation(&self) -> u64 {
        self.bit_rate as u64 / PCM_RATE as u64
    }

    /// Output frames the track's length calls for.
    pub fn pcm_frames(&self) -> u64 {
        let d = self.decimation();
        (self.sample_count + d - 1) / d
    }

    pub fn duration_seconds(&self) -> f64 {
        self.sample_count as f64 / self.bit_rate as f64
    }

    /// Bytes per channel in the data chunk (the last one may be partial).
    pub fn bytes_per_channel(&self) -> u64 {
        (self.sample_count + 7) / 8
    }

    /// Filter length: 512 taps at DSD64, scaling with the rate.
    pub fn filter_taps(&self) -> usize {
        512 * (self.bit_rate as usize / 2_822_400)
    }

    /// The label the app shows for the source format.
    pub fn codec_label(&self) -> String {
        format!("DSD{}", self.bit_rate / 44_100)
    }

    /// The output frame a seek to `seconds` lands on. At or past the end it
    /// is the frame count itself, so the next read reports EOS.
    pub fn seek_frame(&self, seconds: f64) -> u64 {
        let total = self.pcm_frames();
        if seconds > 0.0 && seconds >= self.duration_seconds() {
            return total;
        }
        // Truncating cast is the floor for a non-negative value; NaN maps to
        // 0.0 through `max`, and +inf saturates before the clamp.
        ((seconds.max(0.0) * PCM_RATE as f64) as u64).min(total)
    }

    /// The first byte to feed the filter so that `frame` comes out right:
    /// half the filter's length before it, since the taps reach that far
    /// back. DSF rounds down to a block boundary — the extra preroll bytes
    /// are pushed through the ring and discarded.
    pub fn preroll_byte(&self, frame: u64) -> u64 {
        let first = (frame * self.decimation())
            .saturating_sub(self.filter_taps() as u64 / 2)
            / 8;
        let first = first.min(self.bytes_per_channel());
        if self.container == DsdContainer::Dsf {
            first / self.block_bytes * self.block_bytes
        } else {
            first
        }
    }

    /// Absolute stream offset of `byte_per_channel` in the data chunk.
    pub fn position(&self, byte_per_channel: u64) -> u64 {
        self.data_offset
            + if self.container == DsdContainer::Dsf {
                byte_per_channel / self.block_bytes * self.block_bytes * self.channels as u64
            } else {
                byte_per_channel * self.channels as u64
            }
    }
}

/// The decimation low-pass: a Blackman-windowed sinc with its corner at
/// [`CUTOFF_HZ`], normalised to unity gain.
pub(super) fn filter_coefficients(bit_rate: u32) -> Vec<f64> {
    let taps = 512 * (bit_rate as usize / 2_822_400);
    let mut values = Vec::with_capacity(taps);
    for i in 0..taps {
        let x = i as f64 - (taps - 1) as f64 / 2.0;
        let cutoff = CUTOFF_HZ / bit_rate as f64;
        let window = 0.42 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / (taps - 1) as f64).cos()
            + 0.08 * (4.0 * std::f64::consts::PI * i as f64 / (taps - 1) as f64).cos();
        // x is never exactly 0 (taps is even), but the limit keeps the
        // formula honest if that ever changes.
        let sinc = if x == 0.0 {
            2.0 * cutoff
        } else {
            (2.0 * std::f64::consts::PI * cutoff * x).sin() / (std::f64::consts::PI * x)
        };
        values.push(sinc * window);
    }
    let sum: f64 = values.iter().sum();
    for v in &mut values {
        *v /= sum;
    }
    values
}

/// The DSD → PCM decimator, a port of upstream `dsd_decimator.cpp`.
///
/// A 1-bit stream becomes 176.4 kHz float PCM by one long FIR low-pass
/// evaluated once per `decimation` input bits. The input arrives as whole
/// bytes, so each tap group covers eight bits, and the sum over those eight
/// is precomputed per nibble: two 16-entry lookups per group instead of
/// eight multiply-adds.
///
/// History is a ring of `groups` bytes per channel. Each slot carries how
/// many of its eight bits are real (the high byte) so the very first and
/// very last bytes of a track, which are partly padding, contribute only
/// their valid bits; the fast nibble path runs only once every slot is full.
struct Decimator {
    channels: usize,
    decimation: u64,
    groups: usize,
    position: usize,
    full: usize,
    samples: u64,
    /// Bytes consumed per channel.
    source: u64,
    /// Next output frame to produce.
    frame: u64,
    coefficients: Vec<f64>,
    lookup: Vec<f32>,
    history: Vec<u16>,
}

impl Decimator {
    fn new(
        channels: usize,
        decimation: u64,
        samples: u64,
        coefficients: Vec<f64>,
    ) -> Result<Self, DecodeError> {
        if !(1..=2).contains(&channels) {
            return Err(DecodeError("DSD decoder takes mono or stereo".into()));
        }
        if !matches!(decimation, 16 | 32 | 64 | 128 | 256) {
            return Err(DecodeError(format!("unsupported DSD decimation {decimation}")));
        }
        if samples == 0 {
            return Err(DecodeError("DSD decoder needs a non-empty track".into()));
        }
        let taps = coefficients.len();
        if taps != 32 * decimation as usize {
            return Err(DecodeError("DSD filter length does not match its rate".into()));
        }
        let groups = taps / 8;
        if !groups.is_power_of_two() {
            return Err(DecodeError("DSD filter groups are not a power of two".into()));
        }
        let mut lookup = vec![0f32; groups * 32];
        for g in 0..groups {
            for n in 0..2usize {
                for v in 0..16usize {
                    let mut sum = 0.0f64;
                    for b in 0..4usize {
                        sum += coefficients[g * 8 + n * 4 + b]
                            * if v & (1 << b) != 0 { 1.0 } else { -1.0 };
                    }
                    lookup[g * 32 + n * 16 + v] = sum as f32;
                }
            }
        }
        Ok(Self {
            channels,
            decimation,
            groups,
            position: 0,
            full: 0,
            samples,
            source: 0,
            frame: 0,
            coefficients,
            lookup,
            history: vec![0u16; groups * channels],
        })
    }

    fn value(&self, group: usize, byte: u16) -> f64 {
        let byte = (byte & 0xff) as usize;
        self.lookup[group * 32 + (byte & 15)] as f64
            + self.lookup[group * 32 + 16 + (byte >> 4)] as f64
    }

    /// Restarts the filter at `first_byte` so that `first_frame` is the next
    /// frame produced. The caller guarantees `first_byte` reaches far enough
    /// back ([`DsdFormat::preroll_byte`]).
    fn reset(&mut self, first_byte: u64, first_frame: u64) {
        self.source = first_byte;
        self.frame = first_frame;
        self.position = 0;
        self.full = 0;
        self.history.fill(0);
    }

    /// Pushes one byte per channel and returns the output frame it completed,
    /// if any. `input` is `channels` interleaved MSB-first bytes, or `None`
    /// when flushing the filter tail with padding; `valid` is how many of the
    /// byte's eight bits are real (the high bits — the stream is MSB-first).
    fn push(&mut self, input: Option<&[u8]>, valid: u32) -> Option<[f32; 2]> {
        let groups = self.groups;
        if self.history[self.position] >> 8 == 8 {
            self.full -= 1;
        }
        if valid == 8 {
            self.full += 1;
        }
        for c in 0..self.channels {
            let byte = if valid > 0 {
                input.map(|i| i[c] as u16).unwrap_or(0)
            } else {
                0
            };
            self.history[c * groups + self.position] = ((valid as u16) << 8) | byte;
        }
        self.source += 1;
        // A frame is ready once the ring holds the whole filter window
        // centred on it: `groups * 4` bits = half the taps past its centre.
        let ready = self.source * 8 >= self.frame * self.decimation + (groups * 4) as u64;
        let mut out = [0f32; 2];
        if ready {
            if self.full == groups {
                let mut ring = self.position;
                let mut left = 0.0f64;
                let mut right = 0.0f64;
                for g in 0..groups {
                    left += self.value(g, self.history[ring]);
                    if self.channels == 2 {
                        right += self.value(g, self.history[groups + ring]);
                    }
                    ring = ring.wrapping_sub(1) & (groups - 1);
                }
                out[0] = left as f32;
                if self.channels == 2 {
                    out[1] = right as f32;
                }
            } else {
                for c in 0..self.channels {
                    let mut sum = 0.0f64;
                    let mut ring = self.position;
                    for g in 0..groups {
                        let packed = self.history[c * groups + ring];
                        let count = (packed >> 8) as u32;
                        if count == 8 {
                            sum += self.value(g, packed);
                        } else {
                            // Only the high `count` bits are real; the rest
                            // is padding and contributes nothing.
                            for b in (8 - count)..8 {
                                sum += self.coefficients[g * 8 + b as usize]
                                    * if packed & (1 << b) != 0 { 1.0 } else { -1.0 };
                            }
                        }
                        ring = ring.wrapping_sub(1) & (groups - 1);
                    }
                    out[c] = sum as f32;
                }
            }
            self.frame += 1;
        }
        self.position = (self.position + 1) & (groups - 1);
        ready.then_some(out)
    }

    /// Decodes one block of interleaved MSB-first bytes, or flushes the
    /// filter's tail with padding when `block` is `None`. Appends the produced
    /// frames (`channels` floats each) to `output`.
    fn decode(&mut self, block: Option<&[u8]>, output: &mut Vec<f32>) -> Result<(), DecodeError> {
        let total = (self.samples + self.decimation - 1) / self.decimation;
        if self.frame >= total {
            return Ok(());
        }
        let end_source: u64 = match block {
            Some(bytes) => {
                if bytes.is_empty() || bytes.len() % self.channels != 0 {
                    return Err(DecodeError("misaligned DSD block".into()));
                }
                let count = (bytes.len() / self.channels) as u64;
                if self.source + count > (self.samples + 7) / 8 {
                    return Err(DecodeError("DSD block overruns the sample count".into()));
                }
                self.source + count
            }
            None => {
                if self.source * 8 < self.samples {
                    return Err(DecodeError("DSD flush before the input ended".into()));
                }
                // Padding until the last output frame the track's length
                // calls for has been produced.
                (total * self.decimation + (self.groups * 4) as u64 + 7) / 8
            }
        };
        // How many frames this call can still produce; used only to reserve.
        // Capped: the loop, not this estimate, bounds what is produced.
        let last_frame =
            (end_source as i64 * 8 - (self.groups * 4) as i64) / self.decimation as i64;
        let needed = (last_frame + 1).clamp(0, total as i64) - self.frame as i64;
        if needed > 0 {
            output.reserve((needed as usize).min(1 << 20) * self.channels);
        }
        let mut i = 0usize;
        while self.source < end_source && self.frame < total {
            let valid = match block {
                Some(_) => (self.samples - self.source * 8).min(8) as u32,
                None => 0,
            };
            let input = block.map(|b| &b[i * self.channels..i * self.channels + self.channels]);
            if let Some(frame) = self.push(input, valid) {
                output.extend_from_slice(&frame[..self.channels]);
            }
            i += 1;
        }
        Ok(())
    }
}

/// Header fields read while parsing, before the format is validated.
struct ParsedHeader {
    format: DsdFormat,
}

/// Reads exactly `N` bytes.
fn read_array<const N: usize>(r: &mut impl Read, what: &str) -> Result<[u8; N], DecodeError> {
    let mut buf = [0u8; N];
    r.read_exact(&mut buf)
        .map_err(|e| DecodeError(format!("truncated DSD {what}: {e}")))?;
    Ok(buf)
}

fn read_u64_le(r: &mut impl Read, what: &str) -> Result<u64, DecodeError> {
    Ok(u64::from_le_bytes(read_array(r, what)?))
}

fn read_u32_be(r: &mut impl Read, what: &str) -> Result<u32, DecodeError> {
    Ok(u32::from_be_bytes(read_array(r, what)?))
}

fn read_u64_be(r: &mut impl Read, what: &str) -> Result<u64, DecodeError> {
    Ok(u64::from_be_bytes(read_array(r, what)?))
}

fn read_id(r: &mut impl Read, what: &str) -> Result<[u8; 4], DecodeError> {
    read_array(r, what)
}

/// The stream length, restoring the position afterwards.
fn stream_len<S: Read + Seek>(stream: &mut S) -> Result<u64, DecodeError> {
    let pos = stream
        .stream_position()
        .map_err(|e| DecodeError(format!("DSD stream position: {e}")))?;
    let len = stream
        .seek(SeekFrom::End(0))
        .map_err(|e| DecodeError(format!("DSD stream length: {e}")))?;
    stream
        .seek(SeekFrom::Start(pos))
        .map_err(|e| DecodeError(format!("DSD stream rewind: {e}")))?;
    Ok(len)
}

/// A chunk must fit inside `limit` (the file end); returns its end offset.
fn bounded_end(position: u64, size: u64, limit: u64) -> Result<u64, DecodeError> {
    if position > limit || size > limit - position {
        return Err(DecodeError("DSD chunk exceeds the file".into()));
    }
    Ok(position + size)
}

/// Parses a DSF header from the stream start; leaves the stream positioned at
/// the first audio byte.
fn parse_dsf<S: Read + Seek>(stream: &mut S, len: u64) -> Result<ParsedHeader, DecodeError> {
    if read_id(stream, "chunk id")? != *b"DSD " {
        return Err(DecodeError("missing DSF header".into()));
    }
    if read_u64_le(stream, "chunk size")? != 28 {
        return Err(DecodeError("invalid DSF header".into()));
    }
    let file_end = read_u64_le(stream, "file size")?;
    let metadata_offset = read_u64_le(stream, "metadata offset")?;
    if file_end < 16 || file_end != len {
        return Err(DecodeError(
            "DSF container length does not match the file".into(),
        ));
    }
    if read_id(stream, "format id")? != *b"fmt " {
        return Err(DecodeError("missing DSF format".into()));
    }
    let fmt_size = read_u64_le(stream, "format size")?;
    if !(52..=4096).contains(&fmt_size) {
        return Err(DecodeError("invalid DSF format size".into()));
    }
    let body_len = (fmt_size - 12) as usize;
    let mut body = vec![0u8; body_len];
    stream
        .read_exact(&mut body)
        .map_err(|e| DecodeError(format!("truncated DSF format: {e}")))?;
    if read_id(stream, "data id")? != *b"data" {
        return Err(DecodeError("missing DSF data".into()));
    }
    let data_size = read_u64_le(stream, "data size")?;
    if data_size < 12 {
        return Err(DecodeError("invalid DSF data size".into()));
    }
    let data_offset = stream
        .stream_position()
        .map_err(|e| DecodeError(format!("DSF stream position: {e}")))?;
    let data_bytes = data_size - 12;
    let end = bounded_end(data_offset, data_bytes, file_end)?;
    let metadata_range = if metadata_offset == 0 {
        if end != file_end {
            return Err(DecodeError("invalid DSF metadata offset".into()));
        }
        None
    } else {
        if metadata_offset != end || metadata_offset >= file_end {
            return Err(DecodeError("invalid DSF metadata offset".into()));
        }
        Some((metadata_offset, file_end - metadata_offset))
    };

    // Format body, little-endian: version, format id, channel type, channel
    // count, sampling frequency, bits per sample, sample count, block size,
    // reserved.
    let mut b = body.as_slice();
    fn take<'a>(b: &mut &'a [u8], n: usize) -> Result<&'a [u8], DecodeError> {
        if b.len() < n {
            return Err(DecodeError("incomplete DSF format".into()));
        }
        let (head, tail) = b.split_at(n);
        *b = tail;
        Ok(head)
    }
    if u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap()) != 1
        || u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap()) != 0
    {
        return Err(DecodeError("unsupported DSF format".into()));
    }
    let layout = u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap());
    let channels = u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap());
    if layout != channels || !(1..=2).contains(&channels) {
        return Err(DecodeError("use mono or stereo DSF".into()));
    }
    let bit_rate = u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap());
    let bits = u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap());
    if bits != 1 && bits != 8 {
        return Err(DecodeError("invalid DSF bit order".into()));
    }
    let sample_count = u64::from_le_bytes(take(&mut b, 8)?.try_into().unwrap());
    let block_bytes = u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap()) as u64;
    if u32::from_le_bytes(take(&mut b, 4)?.try_into().unwrap()) != 0 {
        return Err(DecodeError("invalid DSF reserved field".into()));
    }

    let format = DsdFormat::new(
        DsdContainer::Dsf,
        bit_rate,
        channels as usize,
        sample_count,
        data_offset,
        data_bytes,
        bits == 1,
        block_bytes,
        metadata_range,
    )?;
    // The data chunk holds whole blocks per channel; the last block's tail
    // is padding the sample count does not cover.
    let expected = (format.bytes_per_channel() + block_bytes - 1) / block_bytes
        * block_bytes
        * channels as u64;
    if data_bytes != expected {
        return Err(DecodeError(
            "DSF sample count does not match its blocks".into(),
        ));
    }
    Ok(ParsedHeader { format })
}

/// DFF sound properties, from the PROP chunk's SND payload.
struct DffProperties {
    rate: u32,
    channels: usize,
    dst: bool,
}

fn parse_dff_properties(payload: &[u8]) -> Result<DffProperties, DecodeError> {
    if payload.len() < 4 || &payload[..4] != &b"SND "[..] {
        return Err(DecodeError("invalid DFF sound properties".into()));
    }
    let mut b = &payload[4..];
    let mut rate = 0u32;
    let mut channels = 0usize;
    let mut compression: Option<[u8; 4]> = None;
    let mut chunks = 0u32;
    while !b.is_empty() {
        chunks += 1;
        if chunks > 128 || b.len() < 12 {
            return Err(DecodeError("invalid DFF property chunks".into()));
        }
        let id: [u8; 4] = b[..4].try_into().unwrap();
        let size = u64::from_be_bytes(b[4..12].try_into().unwrap());
        if size > (b.len() - 12) as u64 || size + (size & 1) > (b.len() - 12) as u64 {
            return Err(DecodeError("truncated DFF property".into()));
        }
        let end = 12 + size as usize;
        let body = &b[12..end];
        match &id {
            b"FS  " => {
                if rate != 0 || size != 4 {
                    return Err(DecodeError("invalid DFF sample rate".into()));
                }
                rate = u32::from_be_bytes(body.try_into().unwrap());
            }
            b"CHNL" => {
                if channels != 0 || size < 2 {
                    return Err(DecodeError("invalid DFF channel chunk".into()));
                }
                channels = u16::from_be_bytes(body[..2].try_into().unwrap()) as usize;
                if !(1..=2).contains(&channels) || size != 2 + 4 * channels as u64 {
                    return Err(DecodeError("use mono or stereo DFF".into()));
                }
                let first = &body[2..6];
                if channels == 2 && (first != &b"SLFT"[..] || &body[6..10] != &b"SRGT"[..]) {
                    return Err(DecodeError("unsupported DFF channel layout".into()));
                }
            }
            b"CMPR" => {
                if compression.is_some() || size < 5 {
                    return Err(DecodeError("invalid DFF compression".into()));
                }
                let cid: [u8; 4] = body[..4].try_into().unwrap();
                let name_bytes = body[4] as u64;
                if name_bytes + 5 > size {
                    return Err(DecodeError("invalid DFF compression name".into()));
                }
                let padding = size - 5 - name_bytes;
                if !(padding == 0
                    || (padding == 1 && size % 2 == 0 && body[size as usize - 1] == 0))
                {
                    return Err(DecodeError("invalid DFF compression name".into()));
                }
                if &cid != b"DSD " && &cid != b"DST " {
                    return Err(DecodeError("unsupported DFF compression".into()));
                }
                compression = Some(cid);
            }
            _ => {}
        }
        b = &b[end + (size & 1) as usize..];
    }
    let compression = compression.ok_or_else(|| DecodeError("missing DFF compression".into()))?;
    if !SUPPORTED_RATES.contains(&rate) || !(1..=2).contains(&channels) {
        return Err(DecodeError(
            "incomplete or unsupported DFF properties".into(),
        ));
    }
    let dst = &compression == b"DST ";
    if dst && rate != 2_822_400 {
        return Err(DecodeError("DST currently requires DSD64".into()));
    }
    Ok(DffProperties { rate, channels, dst })
}

/// Parses a DFF header from the stream start; leaves the stream positioned at
/// the first audio byte. DST-compressed files are refused.
fn parse_dff<S: Read + Seek>(stream: &mut S, len: u64) -> Result<ParsedHeader, DecodeError> {
    if read_id(stream, "form id")? != *b"FRM8" {
        return Err(DecodeError("missing DFF header".into()));
    }
    let size = read_u64_be(stream, "form size")?;
    if size < 4 || size > u64::MAX - 12 {
        return Err(DecodeError("invalid DFF form size".into()));
    }
    let file_end = size + 12;
    if file_end != len {
        return Err(DecodeError(
            "DFF container length does not match the file".into(),
        ));
    }
    if read_id(stream, "form type")? != *b"DSD " {
        return Err(DecodeError("unsupported DFF form".into()));
    }

    let mut version_seen = false;
    let mut properties: Option<DffProperties> = None;
    let mut data_offset: Option<u64> = None;
    let mut data_bytes = 0u64;
    let mut metadata_range: Option<(u64, u64)> = None;
    let mut scan_position = stream
        .stream_position()
        .map_err(|e| DecodeError(format!("DFF stream position: {e}")))?;
    let mut chunks = 0u32;
    while scan_position < file_end {
        chunks += 1;
        if chunks > MAX_CHUNKS || file_end - scan_position < 12 {
            return Err(DecodeError("invalid DFF chunk count or size".into()));
        }
        stream
            .seek(SeekFrom::Start(scan_position))
            .map_err(|e| DecodeError(format!("DFF seek: {e}")))?;
        let id = read_id(stream, "chunk id")?;
        let size = read_u64_be(stream, "chunk size")?;
        let payload_at = scan_position + 12;
        let end = bounded_end(payload_at, size, file_end)?;
        scan_position = bounded_end(end, size & 1, file_end)?;
        if !version_seen && &id != b"FVER" {
            return Err(DecodeError("DFF must begin with its version".into()));
        }
        match &id {
            b"FVER" => {
                if version_seen || size != 4 {
                    return Err(DecodeError("invalid DFF version chunk".into()));
                }
                let version = read_u32_be(stream, "version")?;
                if version >> 24 != 1 {
                    return Err(DecodeError("unsupported DFF version".into()));
                }
                version_seen = true;
            }
            b"PROP" => {
                if properties.is_some() || data_offset.is_some() || !(4..=65_536).contains(&size) {
                    return Err(DecodeError("invalid DFF properties".into()));
                }
                let mut payload = vec![0u8; size as usize];
                stream
                    .read_exact(&mut payload)
                    .map_err(|e| DecodeError(format!("truncated DFF properties: {e}")))?;
                properties = Some(parse_dff_properties(&payload)?);
            }
            b"DSD " => {
                let Some(p) = properties.as_ref() else {
                    return Err(DecodeError("DFF sound data before its properties".into()));
                };
                if p.dst || data_offset.is_some() {
                    return Err(DecodeError("invalid or duplicate DFF sound data".into()));
                }
                data_offset = Some(payload_at);
                data_bytes = size;
            }
            b"DST " => {
                return Err(DecodeError(
                    "DST-compressed DFF is not supported by this build".into(),
                ));
            }
            b"DSTI" => {
                return Err(DecodeError(
                    "DST-compressed DFF is not supported by this build".into(),
                ));
            }
            b"ID3 " => {
                if metadata_range.is_none() {
                    metadata_range = Some((payload_at, size));
                }
            }
            _ => {}
        }
        // Skip the payload (and its pad byte) unless a branch consumed it.
        stream
            .seek(SeekFrom::Start(scan_position))
            .map_err(|e| DecodeError(format!("DFF seek: {e}")))?;
    }
    if !version_seen {
        return Err(DecodeError("missing DFF version".into()));
    }
    let p = properties.ok_or_else(|| DecodeError("missing DFF properties".into()))?;
    if p.dst {
        return Err(DecodeError(
            "DST-compressed DFF is not supported by this build".into(),
        ));
    }
    let data_offset = data_offset.ok_or_else(|| DecodeError("missing DFF data".into()))?;
    if data_bytes == 0 || data_bytes % p.channels as u64 != 0 {
        return Err(DecodeError("misaligned DFF data".into()));
    }
    // DFF declares no sample count: the data chunk's size is the length.
    let sample_count = data_bytes / p.channels as u64 * 8;
    let format = DsdFormat::new(
        DsdContainer::Dff,
        p.rate,
        p.channels,
        sample_count,
        data_offset,
        data_bytes,
        false,
        DSF_BLOCK_BYTES,
        metadata_range,
    )?;
    stream
        .seek(SeekFrom::Start(data_offset))
        .map_err(|e| DecodeError(format!("DFF seek: {e}")))?;
    Ok(ParsedHeader { format })
}

/// Sniffs the container magic at the stream start.
pub(super) fn sniff_magic(magic: &[u8; 4]) -> bool {
    magic == b"DSD " || magic == b"FRM8"
}

/// A DSD track opened for playback: header parsed, filter armed, stream
/// positioned at the first audio byte.
pub struct DsdDecoder<S: Read + Seek> {
    stream: S,
    format: DsdFormat,
    decimator: Decimator,
    /// Per-channel bytes consumed from the data chunk.
    byte_position: u64,
    /// Where the stream currently sits, so sequential block reads never
    /// re-seek.
    stream_pos: u64,
    /// Interleaved stereo f32 left over from the last decoded block.
    pending: Vec<f32>,
    pending_cursor: usize,
    sanitized_samples: u64,
    codec: String,
}

impl<S: Read + Seek> DsdDecoder<S> {
    /// Opens a DSD stream. The stream must sit at its start; it is left
    /// positioned at the first audio byte.
    pub fn open(mut stream: S) -> Result<Self, DecodeError> {
        stream
            .seek(SeekFrom::Start(0))
            .map_err(|e| DecodeError(format!("DSD rewind: {e}")))?;
        let len = stream_len(&mut stream)?;
        stream
            .seek(SeekFrom::Start(0))
            .map_err(|e| DecodeError(format!("DSD rewind: {e}")))?;
        let magic = read_array::<4>(&mut stream, "magic")?;
        stream
            .seek(SeekFrom::Start(0))
            .map_err(|e| DecodeError(format!("DSD rewind: {e}")))?;
        let parsed = if &magic == b"DSD " {
            parse_dsf(&mut stream, len)?
        } else if &magic == b"FRM8" {
            parse_dff(&mut stream, len)?
        } else {
            return Err(DecodeError("not a DSD stream".into()));
        };
        let format = parsed.format;
        let data_offset = format.data_offset;
        let coefficients = filter_coefficients(format.bit_rate);
        let decimator = Decimator::new(
            format.channels,
            format.decimation(),
            format.sample_count,
            coefficients,
        )?;
        let codec = format.codec_label();
        stream
            .seek(SeekFrom::Start(data_offset))
            .map_err(|e| DecodeError(format!("DSD seek: {e}")))?;
        Ok(Self {
            stream,
            format,
            decimator,
            byte_position: 0,
            stream_pos: data_offset,
            pending: Vec::new(),
            pending_cursor: 0,
            sanitized_samples: 0,
            codec,
        })
    }

    pub fn format(&self) -> &DsdFormat {
        &self.format
    }

    pub fn sample_rate(&self) -> u32 {
        PCM_RATE
    }

    pub fn channels(&self) -> usize {
        self.format.channels
    }

    pub fn codec(&self) -> &str {
        &self.codec
    }

    /// DSD is 1-bit; the decimated output is float.
    pub fn bit_depth(&self) -> u32 {
        1
    }

    pub fn duration_seconds(&self) -> Option<f64> {
        Some(self.format.duration_seconds())
    }

    /// Output frames produced since open/last seek.
    pub fn decoded_frames(&self) -> u64 {
        self.decimator.frame
    }

    /// Position of the next frame returned to the caller.
    pub fn position_seconds(&self) -> f64 {
        let pending = (self.pending.len().saturating_sub(self.pending_cursor) / 2) as u64;
        self.decimator.frame.saturating_sub(pending) as f64 / PCM_RATE as f64
    }

    pub fn sanitized_samples(&self) -> u64 {
        self.sanitized_samples
    }

    pub fn implementation(&self) -> &str {
        "BitChord DSD decimator"
    }

    pub fn layout(&self) -> String {
        if self.format.channels == 1 {
            "mono".into()
        } else {
            "stereo".into()
        }
    }

    /// The source's constant bit rate; DSD has no VBR estimate to make.
    pub fn estimated_kbps(&self) -> Option<u32> {
        Some(self.format.bit_rate / 1000 * self.format.channels as u32)
    }

    /// Seeks to `seconds` in source time. The filter restarts half a filter
    /// length earlier, so the first frame out is the requested one.
    pub fn seek_seconds(&mut self, seconds: f64) -> Result<(), DecodeError> {
        let frame = self.format.seek_frame(seconds);
        let first_byte = self.format.preroll_byte(frame);
        self.decimator.reset(first_byte, frame);
        self.byte_position = first_byte;
        let pos = self.format.position(first_byte);
        self.stream
            .seek(SeekFrom::Start(pos))
            .map_err(|e| DecodeError(format!("DSD seek: {e}")))?;
        self.stream_pos = pos;
        self.pending.clear();
        self.pending_cursor = 0;
        Ok(())
    }

    /// Bytes the next block read takes from the file.
    fn read_size(&self) -> u64 {
        let bpc = self.format.bytes_per_channel();
        if self.format.container == DsdContainer::Dsf {
            // The data chunk holds whole blocks; the last block's tail is
            // padding the sample count does not cover.
            self.format.block_bytes * self.format.channels as u64
        } else {
            (DFF_READ_BYTES / self.format.channels as u64).min(bpc - self.byte_position)
                * self.format.channels as u64
        }
    }

    /// Reads the next block and normalises it to interleaved MSB-first bytes.
    /// `None` when the data chunk is exhausted (the filter tail still flushes).
    fn read_block(&mut self) -> Result<Option<Vec<u8>>, DecodeError> {
        let bpc = self.format.bytes_per_channel();
        if self.byte_position >= bpc {
            return Ok(None);
        }
        let size = self.read_size();
        let pos = self.format.position(self.byte_position);
        if self.stream_pos != pos {
            self.stream
                .seek(SeekFrom::Start(pos))
                .map_err(|e| DecodeError(format!("DSD seek: {e}")))?;
            self.stream_pos = pos;
        }
        let mut buf = vec![0u8; size as usize];
        self.stream
            .read_exact(&mut buf)
            .map_err(|e| DecodeError(format!("read DSD data: {e}")))?;
        self.stream_pos += size;
        let channels = self.format.channels;
        let count = ((size / channels as u64).min(bpc - self.byte_position)) as usize;
        let mut normalized = vec![0u8; count * channels];
        for frame in 0..count {
            for channel in 0..channels {
                let index = if self.format.container == DsdContainer::Dsf {
                    channel * self.format.block_bytes as usize + frame
                } else {
                    frame * channels + channel
                };
                let value = buf[index];
                normalized[frame * channels + channel] = if self.format.lsb_first {
                    value.reverse_bits()
                } else {
                    value
                };
            }
        }
        self.byte_position += count as u64;
        Ok(Some(normalized))
    }

    fn drain_pending(&mut self, out: &mut Vec<f32>, max_frames: usize) {
        if self.pending_cursor < self.pending.len() {
            let take = (self.pending.len() - self.pending_cursor).min(max_frames * 2 - out.len());
            out.extend_from_slice(&self.pending[self.pending_cursor..self.pending_cursor + take]);
            self.pending_cursor += take;
        }
    }

    /// Reads up to `max_frames` output frames as interleaved stereo f32 (mono
    /// is upmixed). Empty slice = EOS.
    pub fn read_stereo(&mut self, max_frames: usize) -> Result<Vec<f32>, DecodeError> {
        let mut out = Vec::with_capacity(max_frames * 2);
        self.drain_pending(&mut out, max_frames);
        while out.len() < max_frames * 2 {
            if self.decimator.frame >= self.format.pcm_frames() {
                break;
            }
            let block = self.read_block()?;
            let mut pcm = Vec::new();
            self.decimator.decode(block.as_deref(), &mut pcm)?;
            if pcm.is_empty() {
                // A block always covers at least one output frame at the
                // supported rates; only a spent flush returns nothing.
                if block.is_none() {
                    break;
                }
                continue;
            }
            let mut stereo: Vec<f32> = if self.format.channels == 1 {
                pcm.iter().flat_map(|s| [*s, *s]).collect()
            } else {
                pcm
            };
            for s in &mut stereo {
                if !s.is_finite() {
                    *s = 0.0;
                    self.sanitized_samples += 1;
                }
            }
            self.pending = stereo;
            self.pending_cursor = 0;
            self.drain_pending(&mut out, max_frames);
        }
        Ok(out)
    }
}

/// What the tag reader needs from a DSD file without decoding audio.
#[derive(Debug, Clone)]
pub struct DsdInfo {
    pub container: DsdContainer,
    pub bit_rate: u32,
    pub channels: usize,
    pub sample_count: u64,
    pub duration_seconds: f64,
    /// Location of the container's ID3 metadata, when it has one.
    pub metadata_range: Option<(u64, u64)>,
}

/// Reads a DSD file's header only. Used by the local-library metadata path,
/// which lofty cannot read (it has no DSF/DFF support).
pub(crate) fn probe(path: &str) -> Option<DsdInfo> {
    let file = std::fs::File::open(path).ok()?;
    let decoder = DsdDecoder::open(file).ok()?;
    let format = decoder.format();
    Some(DsdInfo {
        container: format.container,
        bit_rate: format.bit_rate,
        channels: format.channels,
        sample_count: format.sample_count,
        duration_seconds: format.duration_seconds(),
        metadata_range: format.metadata_range,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use super::super::{SourceKind, SymphoniaDecoder};
    use std::io::Cursor;

    /// Deterministic per-channel bytes (the normalized, MSB-first domain).
    fn test_bits(channels: usize, bytes_per_channel: usize, seed: u32) -> Vec<Vec<u8>> {
        let mut state = seed;
        let mut next = move || {
            state = state.wrapping_mul(1_664_525).wrapping_add(1_013_904_223);
            (state >> 24) as u8
        };
        let mut out = Vec::with_capacity(channels);
        for _ in 0..channels {
            let mut channel = Vec::with_capacity(bytes_per_channel);
            for _ in 0..bytes_per_channel {
                channel.push(next());
            }
            out.push(channel);
        }
        out
    }

    fn reverse8(value: u8) -> u8 {
        value.reverse_bits()
    }

    /// Builds a DSF file around per-channel normalized bytes.
    fn build_dsf(
        bit_rate: u32,
        channels: usize,
        sample_count: u64,
        lsb_first: bool,
        bits: &[Vec<u8>],
    ) -> Vec<u8> {
        let bpc = (sample_count + 7) / 8;
        let blocks = (bpc + DSF_BLOCK_BYTES - 1) / DSF_BLOCK_BYTES;
        let data_bytes = blocks * DSF_BLOCK_BYTES * channels as u64;
        let mut out = Vec::new();
        out.extend_from_slice(b"DSD ");
        out.extend_from_slice(&28u64.to_le_bytes());
        // Patched once the length is known.
        let file_end_at = out.len();
        out.extend_from_slice(&0u64.to_le_bytes());
        out.extend_from_slice(&0u64.to_le_bytes()); // no metadata
        out.extend_from_slice(b"fmt ");
        out.extend_from_slice(&52u64.to_le_bytes());
        out.extend_from_slice(&1u32.to_le_bytes()); // version
        out.extend_from_slice(&0u32.to_le_bytes()); // format id
        out.extend_from_slice(&(channels as u32).to_le_bytes()); // channel type
        out.extend_from_slice(&(channels as u32).to_le_bytes());
        out.extend_from_slice(&bit_rate.to_le_bytes());
        out.extend_from_slice(&(if lsb_first { 1u32 } else { 8u32 }).to_le_bytes());
        out.extend_from_slice(&sample_count.to_le_bytes());
        out.extend_from_slice(&(DSF_BLOCK_BYTES as u32).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes()); // reserved
        out.extend_from_slice(b"data");
        out.extend_from_slice(&(12 + data_bytes).to_le_bytes());
        let data_offset = out.len() as u64;
        let file_end = data_offset + data_bytes;
        out[file_end_at..file_end_at + 8].copy_from_slice(&file_end.to_le_bytes());
        debug_assert_eq!(data_offset, 28 + 52 + 12);
        for blk in 0..blocks {
            for c in 0..channels {
                for i in 0..DSF_BLOCK_BYTES {
                    let m = blk * DSF_BLOCK_BYTES + i;
                    let byte = if m < bpc {
                        let v = bits[c][m as usize];
                        if lsb_first { reverse8(v) } else { v }
                    } else {
                        0
                    };
                    out.push(byte);
                }
            }
        }
        out
    }

    /// Builds a plain (non-DST) DFF file around interleaved normalized bytes.
    fn build_dff(bit_rate: u32, channels: usize, interleaved: &[u8]) -> Vec<u8> {
        let mut prop = Vec::new();
        prop.extend_from_slice(b"SND ");
        prop.extend_from_slice(b"FS  ");
        prop.extend_from_slice(&4u64.to_be_bytes());
        prop.extend_from_slice(&bit_rate.to_be_bytes());
        prop.extend_from_slice(b"CHNL");
        prop.extend_from_slice(&(2 + 4 * channels as u64).to_be_bytes());
        prop.extend_from_slice(&(channels as u16).to_be_bytes());
        if channels == 2 {
            prop.extend_from_slice(b"SLFT");
            prop.extend_from_slice(b"SRGT");
        } else {
            prop.extend_from_slice(b"SLFT");
        }
        prop.extend_from_slice(b"CMPR");
        prop.extend_from_slice(&5u64.to_be_bytes());
        prop.extend_from_slice(b"DSD ");
        prop.push(0); // empty compression name
        prop.push(0); // pad to even

        let mut chunks = Vec::new();
        chunks.extend_from_slice(b"FVER");
        chunks.extend_from_slice(&4u64.to_be_bytes());
        chunks.extend_from_slice(&0x0100_0000u32.to_be_bytes());
        chunks.extend_from_slice(b"PROP");
        chunks.extend_from_slice(&(prop.len() as u64).to_be_bytes());
        chunks.extend_from_slice(&prop);
        chunks.extend_from_slice(b"DSD ");
        chunks.extend_from_slice(&(interleaved.len() as u64).to_be_bytes());
        chunks.extend_from_slice(interleaved);
        if interleaved.len() % 2 == 1 {
            chunks.push(0);
        }

        let mut out = Vec::new();
        out.extend_from_slice(b"FRM8");
        out.extend_from_slice(&(4 + chunks.len() as u64).to_be_bytes());
        out.extend_from_slice(b"DSD ");
        out.extend_from_slice(&chunks);
        out
    }

    fn interleaved_bits(bits: &[Vec<u8>]) -> Vec<u8> {
        let channels = bits.len();
        let bpc = bits[0].len();
        let mut out = Vec::with_capacity(bpc * channels);
        for m in 0..bpc {
            for c in 0..channels {
                out.push(bits[c][m]);
            }
        }
        out
    }

    /// Direct convolution reference: coefficient `k` multiplies the bit
    /// `taps/2 - 1 - k` before the frame's centre; bits outside the track
    /// contribute nothing.
    fn reference_frame(
        format: &DsdFormat,
        coeffs: &[f64],
        bits: &[Vec<u8>],
        frame: u64,
        channel: usize,
    ) -> f64 {
        let taps = format.filter_taps();
        let center = frame * format.decimation();
        let mut sum = 0.0;
        for k in 0..taps {
            let t = center as i64 + (taps / 2) as i64 - 1 - k as i64;
            if t < 0 || t >= format.sample_count as i64 {
                continue;
            }
            let t = t as u64;
            let byte = bits[channel][(t / 8) as usize];
            let bit = (byte >> (7 - (t % 8))) & 1;
            sum += coeffs[k] * if bit == 1 { 1.0 } else { -1.0 };
        }
        sum
    }

    fn read_all(decoder: &mut DsdDecoder<Cursor<Vec<u8>>>, chunk: usize) -> Vec<f32> {
        let mut out = Vec::new();
        loop {
            let part = decoder.read_stereo(chunk).unwrap();
            if part.is_empty() {
                break;
            }
            out.extend(part);
        }
        out
    }

    fn open_bytes(bytes: Vec<u8>) -> DsdDecoder<Cursor<Vec<u8>>> {
        DsdDecoder::open(Cursor::new(bytes)).expect("generated DSD must open")
    }

    #[test]
    fn filter_is_unity_gain_and_symmetric() {
        for bit_rate in SUPPORTED_RATES {
            let coeffs = filter_coefficients(bit_rate);
            let taps = 512 * (bit_rate as usize / 2_822_400);
            assert_eq!(coeffs.len(), taps);
            assert_eq!(taps, 32 * (bit_rate as usize / PCM_RATE as usize));
            let sum: f64 = coeffs.iter().sum();
            assert!((sum - 1.0).abs() < 1e-12, "rate {bit_rate} sum {sum}");
            for i in 0..taps / 2 {
                assert!(
                    (coeffs[i] - coeffs[taps - 1 - i]).abs() < 1e-15,
                    "rate {bit_rate} tap {i} is asymmetric"
                );
            }
        }
    }

    #[test]
    fn dsf_decodes_to_the_reference_convolution() {
        let sample_count = 100_000 + 3; // partial last byte, four DSF blocks
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 7);
        let bytes = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let mut decoder = open_bytes(bytes);
        assert_eq!(decoder.sample_rate(), PCM_RATE);
        assert_eq!(decoder.channels(), 2);
        assert_eq!(decoder.codec(), "DSD64");
        assert_eq!(decoder.bit_depth(), 1);
        let format = decoder.format().clone();
        assert_eq!(format.pcm_frames(), (sample_count + 15) / 16);
        assert!((decoder.duration_seconds().unwrap() - sample_count as f64 / 2_822_400.0).abs() < 1e-12);

        let pcm = read_all(&mut decoder, 4096);
        assert_eq!(pcm.len() as u64, format.pcm_frames() * 2);
        let coeffs = filter_coefficients(format.bit_rate);
        for frame in 0..format.pcm_frames() {
            for c in 0..2 {
                let expected = reference_frame(&format, &coeffs, &bits, frame, c);
                let got = pcm[(frame * 2 + c as u64) as usize] as f64;
                assert!(
                    (expected - got).abs() < 1e-5,
                    "frame {frame} ch {c}: expected {expected}, got {got}"
                );
            }
        }
    }

    #[test]
    fn dff_and_lsb_first_dsf_decode_identically() {
        // A multiple of 8: DFF derives its sample count from the data chunk's
        // size, so a partial last byte would make the two containers disagree
        // about the track's length rather than about its bytes.
        let sample_count = 50_008;
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 99);
        let dsf = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let dff = build_dff(2_822_400, 2, &interleaved_bits(&bits));
        let mut a = open_bytes(dsf);
        let mut b = open_bytes(dff);
        assert_eq!(a.format().container, DsdContainer::Dsf);
        assert_eq!(b.format().container, DsdContainer::Dff);
        assert_eq!(read_all(&mut a, 8192), read_all(&mut b, 8192));
    }

    #[test]
    fn read_is_independent_of_the_pull_size() {
        let sample_count = 40_000 + 1;
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 5);
        let bytes = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let reference = read_all(&mut open_bytes(bytes.clone()), 8192);
        for chunk in [1, 7, 512, 1023, 4096] {
            assert_eq!(read_all(&mut open_bytes(bytes.clone()), chunk), reference, "chunk {chunk}");
        }
    }

    #[test]
    fn mono_is_upmixed_to_stereo() {
        let sample_count = 20_000;
        let bits = test_bits(1, ((sample_count + 7) / 8) as usize, 3);
        let bytes = build_dsf(2_822_400, 1, sample_count, true, &bits);
        let mut decoder = open_bytes(bytes);
        assert_eq!(decoder.channels(), 1);
        let pcm = read_all(&mut decoder, 4096);
        assert_eq!(pcm.len() as u64, decoder.format().pcm_frames() * 2);
        assert!(pcm.chunks_exact(2).all(|p| p[0] == p[1]));
    }

    #[test]
    fn seek_reproduces_the_from_the_start_decode() {
        let sample_count = 282_240 + 5; // 0.1 s: seeks cross DSF block boundaries
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 11);
        let bytes = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let mut baseline_decoder = open_bytes(bytes.clone());
        let baseline = read_all(&mut baseline_decoder, 8192);
        let total = baseline.len() / 2;

        let mut decoder = open_bytes(bytes);
        for target in [0.0, 0.0007, 0.025, 0.05, 0.09] {
            decoder.seek_seconds(target).unwrap();
            let frame = (target * PCM_RATE as f64) as usize;
            assert!(
                (decoder.position_seconds() - frame as f64 / PCM_RATE as f64).abs() < 1e-9,
                "seek {target} must report the requested frame before reading"
            );
            let samples = decoder.read_stereo(17).unwrap();
            assert_eq!(samples.len(), 34);
            let start = frame * 2;
            assert!(
                samples
                    .iter()
                    .zip(&baseline[start..start + 34])
                    .all(|(a, b)| (a - b).abs() < 1e-6),
                "seek {target} must return the same PCM as a from-the-start decode"
            );
        }
        // Past the end: EOS, and the position honestly reports the end.
        decoder.seek_seconds(5.0).unwrap();
        assert!(decoder.read_stereo(64).unwrap().is_empty());
        assert!((decoder.position_seconds() - total as f64 / PCM_RATE as f64).abs() < 1e-9);
        // Back to the start.
        decoder.seek_seconds(0.0).unwrap();
        assert_eq!(decoder.read_stereo(64).unwrap(), baseline[..128]);
    }

    #[test]
    fn higher_rates_decimate_to_the_same_pcm_rate() {
        for (bit_rate, label) in [
            (5_644_800, "DSD128"),
            (11_289_600, "DSD256"),
            (22_579_200, "DSD512"),
            (45_158_400, "DSD1024"),
        ] {
            let sample_count = bit_rate as u64 / 20 + 1;
            let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 13);
            let bytes = build_dsf(bit_rate, 2, sample_count, true, &bits);
            let mut decoder = open_bytes(bytes);
            assert_eq!(decoder.codec(), label);
            assert_eq!(decoder.sample_rate(), PCM_RATE);
            let format = decoder.format().clone();
            let pcm = read_all(&mut decoder, 4096);
            assert_eq!(pcm.len() as u64, format.pcm_frames() * 2, "{label}");
            // Spot-check against the reference at a few frames.
            let coeffs = filter_coefficients(bit_rate);
            for frame in (0..format.pcm_frames()).step_by(97) {
                for c in 0..2 {
                    let expected = reference_frame(&format, &coeffs, &bits, frame, c);
                    let got = pcm[(frame * 2 + c as u64) as usize] as f64;
                    assert!((expected - got).abs() < 1e-5, "{label} frame {frame} ch {c}");
                }
            }
            // And a mid-track seek lands on the same frames.
            let mut sought = open_bytes(build_dsf(bit_rate, 2, sample_count, true, &bits));
            sought.seek_seconds(0.02).unwrap();
            let frame = (0.02 * PCM_RATE as f64) as usize;
            let got = sought.read_stereo(31).unwrap();
            let start = frame * 2;
            assert!(
                got.iter()
                    .zip(&pcm[start..start + 62])
                    .all(|(a, b)| (a - b).abs() < 1e-6),
                "{label} seek"
            );
        }
    }

    #[test]
    fn a_track_shorter_than_the_filter_still_flushes_every_frame() {
        let sample_count = 100; // far shorter than the 512-tap filter
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 17);
        let bytes = build_dff(2_822_400, 2, &interleaved_bits(&bits));
        let mut decoder = open_bytes(bytes);
        let format = decoder.format().clone();
        assert_eq!(format.pcm_frames(), 7);
        let pcm = read_all(&mut decoder, 4096);
        assert_eq!(pcm.len(), 14);
        let coeffs = filter_coefficients(format.bit_rate);
        for frame in 0..format.pcm_frames() {
            for c in 0..2 {
                let expected = reference_frame(&format, &coeffs, &bits, frame, c);
                assert!((expected - pcm[(frame * 2 + c as u64) as usize] as f64).abs() < 1e-5);
            }
        }
    }

    #[test]
    fn malformed_headers_are_refused() {
        let sample_count = 8_000;
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 23);
        let good_dsf = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let good_dff = build_dff(2_822_400, 2, &interleaved_bits(&bits));

        // Not DSD at all.
        assert!(DsdDecoder::open(Cursor::new(b"RIFF".to_vec())).is_err());
        // Truncated.
        assert!(DsdDecoder::open(Cursor::new(good_dsf[..40].to_vec())).is_err());
        assert!(DsdDecoder::open(Cursor::new(good_dff[..40].to_vec())).is_err());

        // DSF layout: 28-byte DSD chunk, 52-byte fmt chunk (12-byte header
        // + 40-byte body), 12-byte data header, then audio. Body fields:
        // rate at 56, block size at 72; data size at 84; file size at 12.
        const RATE_AT: usize = 56;
        const BLOCK_AT: usize = 72;
        const DATA_SIZE_AT: usize = 84;

        // DSF with a wrong block size.
        let mut bad = good_dsf.clone();
        bad[BLOCK_AT..BLOCK_AT + 4].copy_from_slice(&8192u32.to_le_bytes());
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());

        // DSF whose data chunk does not match its sample count.
        let mut bad = good_dsf.clone();
        bad[DATA_SIZE_AT..DATA_SIZE_AT + 8].copy_from_slice(&24u64.to_le_bytes());
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());

        // DSF with an unsupported rate.
        let mut bad = good_dsf.clone();
        bad[RATE_AT..RATE_AT + 4].copy_from_slice(&1_000_000u32.to_le_bytes());
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());

        // DFF without its version chunk first.
        let mut bad = good_dff.clone();
        bad[16..20].copy_from_slice(b"PROP");
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());

        // DFF declaring DST compression.
        let mut bad = good_dff.clone();
        let cmpr = bad
            .windows(4)
            .position(|w| w == &b"CMPR"[..])
            .expect("CMPR chunk");
        bad[cmpr + 12..cmpr + 16].copy_from_slice(b"DST ");
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());

        // A file whose declared length disagrees with its bytes.
        let mut bad = good_dsf.clone();
        bad[12..20].copy_from_slice(&(good_dsf.len() as u64 + 4096).to_le_bytes());
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());
    }

    #[test]
    fn probe_reads_the_header_without_decoding() {
        let sample_count = 2_822_400; // one second
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 29);
        let bytes = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let path = std::env::temp_dir().join(format!("bitchord-dsd-probe-{}.dsf", std::process::id()));
        std::fs::write(&path, &bytes).unwrap();
        let info = probe(path.to_str().unwrap()).expect("probe must read a DSF header");
        assert_eq!(info.container, DsdContainer::Dsf);
        assert_eq!(info.bit_rate, 2_822_400);
        assert_eq!(info.channels, 2);
        assert_eq!(info.sample_count, sample_count);
        assert!((info.duration_seconds - 1.0).abs() < 1e-9);
        assert_eq!(info.metadata_range, None);
        std::fs::remove_file(&path).ok();

        // A non-DSD file probes as None.
        let wav = std::env::temp_dir().join(format!("bitchord-dsd-probe-{}.wav", std::process::id()));
        std::fs::write(&wav, b"RIFF").unwrap();
        assert!(probe(wav.to_str().unwrap()).is_none());
        std::fs::remove_file(&wav).ok();
    }

    #[test]
    fn the_shared_decoder_dispatches_dsd_by_content() {
        // A .dsf opens through the same entry point every other format uses,
        // and the same bytes under a misleading extension still decode: the
        // sniff reads the magic, not the name. The track is ~35 ms so the
        // 20 ms seek lands mid-track.
        let sample_count = 100_000 + 1;
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 31);
        let bytes = build_dsf(2_822_400, 2, sample_count, true, &bits);
        let dir = std::env::temp_dir();
        for name in [
            format!("bitchord-dsd-e2e-{}.dsf", std::process::id()),
            format!("bitchord-dsd-e2e-{}.m4a", std::process::id()),
        ] {
            let path = dir.join(&name);
            std::fs::write(&path, &bytes).unwrap();
            let mut decoder = SymphoniaDecoder::open(
                &SourceKind::parse(path.to_str().unwrap()),
                &Default::default(),
            )
            .expect("DSD bytes must open through the shared decoder");
            assert_eq!(decoder.sample_rate(), PCM_RATE, "{name}");
            assert_eq!(decoder.codec(), "DSD64", "{name}");
            assert_eq!(decoder.channels(), 2, "{name}");
            assert_eq!(decoder.bit_depth(), 1, "{name}");
            let mut pcm = Vec::new();
            loop {
                let part = decoder.read_stereo(4096).unwrap();
                if part.is_empty() {
                    break;
                }
                pcm.extend(part);
            }
            let frames = (sample_count + 15) / 16;
            assert_eq!(pcm.len() as u64, frames * 2, "{name}");
            // Seek through the shared entry point lands on the same frames.
            decoder.seek_seconds(0.02).unwrap();
            let start = ((0.02 * PCM_RATE as f64) as usize) * 2;
            let sought = decoder.read_stereo(31).unwrap();
            assert!(
                sought
                    .iter()
                    .zip(&pcm[start..start + 62])
                    .all(|(a, b)| (a - b).abs() < 1e-6),
                "{name} seek"
            );
            std::fs::remove_file(&path).ok();
        }
    }

    #[test]
    fn a_dsf_with_a_metadata_chunk_plays_and_reports_the_tag_location() {
        let sample_count = 20_000 + 7;
        let bits = test_bits(2, ((sample_count + 7) / 8) as usize, 37);
        let plain = build_dsf(2_822_400, 2, sample_count, true, &bits);
        // Append a minimal ID3 header and point the metadata offset at it.
        let tag = b"ID3\x04\x00\x00\x00\x00\x00\x00";
        let mut with_tag = plain.clone();
        with_tag.extend_from_slice(tag);
        let data_end = plain.len() as u64;
        let tagged_len = with_tag.len() as u64;
        with_tag[12..20].copy_from_slice(&tagged_len.to_le_bytes());
        with_tag[20..28].copy_from_slice(&data_end.to_le_bytes());

        let mut a = open_bytes(plain);
        let mut b = open_bytes(with_tag.clone());
        assert_eq!(read_all(&mut a, 8192), read_all(&mut b, 8192));
        assert_eq!(
            b.format().metadata_range,
            Some((data_end, tag.len() as u64))
        );

        // And a metadata offset that does not sit at the data end is refused.
        let mut bad = with_tag;
        bad[20..28].copy_from_slice(&(data_end - 4096).to_le_bytes());
        assert!(DsdDecoder::open(Cursor::new(bad)).is_err());
    }
}
