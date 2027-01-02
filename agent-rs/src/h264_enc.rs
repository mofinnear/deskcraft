use crate::protocol::{encode_video_packet, FRAME_TYPE_H264_DELTA, FRAME_TYPE_H264_KEY};
use openh264::{
    encoder::{BitRate, Encoder, EncoderConfig, FrameRate, FrameType, IntraFramePeriod, UsageType},
    formats::{RgbSliceU8, YUVBuffer},
    OpenH264API,
};

pub const DIRTY_GRID_COLS: usize = 8;
pub const DIRTY_GRID_ROWS: usize = 6;
pub const DIRTY_GRID_TILES: usize = DIRTY_GRID_COLS * DIRTY_GRID_ROWS;

/// 8x6 block-level dirty rectangle detector and temporal pixel stabilizer.
/// Eliminates subpixel anti-aliasing jitter on static regions so OpenH264
/// ScreenContentRealTime emits zero-byte P_SKIP macroblocks.
pub struct DirtyGridTracker {
    width: u32,
    height: u32,
    prev_rgb: Vec<u8>,
    prev_hashes: [u64; DIRTY_GRID_TILES],
    initialized: bool,
}

impl DirtyGridTracker {
    pub fn new() -> Self {
        Self {
            width: 0,
            height: 0,
            prev_rgb: Vec::new(),
            prev_hashes: [0; DIRTY_GRID_TILES],
            initialized: false,
        }
    }

    pub fn reset(&mut self) {
        self.initialized = false;
        self.width = 0;
        self.height = 0;
        self.prev_hashes = [0; DIRTY_GRID_TILES];
    }

    /// Compares `rgb` (width x height x 3) against the previous frame across an 8x6 grid.
    /// Returns `(dirty_tiles, total_tiles)`.
    /// When `1..=16` tiles changed, static tiles are copied back from `prev_rgb` (temporal denoise).
    pub fn process(&mut self, rgb: &mut [u8], width: u32, height: u32) -> (usize, usize) {
        let w = width as usize;
        let h = height as usize;
        let expected = w.saturating_mul(h).saturating_mul(3);
        if w == 0 || h == 0 || rgb.len() < expected {
            return (DIRTY_GRID_TILES, DIRTY_GRID_TILES);
        }

        let mut hashes = [0u64; DIRTY_GRID_TILES];
        for row in 0..DIRTY_GRID_ROWS {
            let y0 = (row * h) / DIRTY_GRID_ROWS;
            let y1 = ((row + 1) * h) / DIRTY_GRID_ROWS;
            for col in 0..DIRTY_GRID_COLS {
                let x0 = (col * w) / DIRTY_GRID_COLS;
                let x1 = ((col + 1) * w) / DIRTY_GRID_COLS;
                hashes[row * DIRTY_GRID_COLS + col] = tile_fnv1a(rgb, w, x0, y0, x1, y1);
            }
        }

        if !self.initialized
            || self.width != width
            || self.height != height
            || self.prev_rgb.len() != expected
        {
            self.width = width;
            self.height = height;
            self.prev_rgb.resize(expected, 0);
            self.prev_rgb.copy_from_slice(&rgb[..expected]);
            self.prev_hashes = hashes;
            self.initialized = true;
            return (DIRTY_GRID_TILES, DIRTY_GRID_TILES);
        }

        let mut dirty_mask = [false; DIRTY_GRID_TILES];
        let mut dirty_count = 0usize;
        for i in 0..DIRTY_GRID_TILES {
            if hashes[i] != self.prev_hashes[i] {
                dirty_mask[i] = true;
                dirty_count += 1;
            }
        }

        if dirty_count == 0 {
            return (0, DIRTY_GRID_TILES);
        }

        if dirty_count <= 16 {
            for row in 0..DIRTY_GRID_ROWS {
                let y0 = (row * h) / DIRTY_GRID_ROWS;
                let y1 = ((row + 1) * h) / DIRTY_GRID_ROWS;
                for col in 0..DIRTY_GRID_COLS {
                    let idx = row * DIRTY_GRID_COLS + col;
                    let x0 = (col * w) / DIRTY_GRID_COLS;
                    let x1 = ((col + 1) * w) / DIRTY_GRID_COLS;
                    if x1 <= x0 || y1 <= y0 {
                        continue;
                    }
                    let row_bytes = (x1 - x0) * 3;
                    if dirty_mask[idx] {
                        for y in y0..y1 {
                            let start = (y * w + x0) * 3;
                            self.prev_rgb[start..start + row_bytes]
                                .copy_from_slice(&rgb[start..start + row_bytes]);
                        }
                        self.prev_hashes[idx] = hashes[idx];
                    } else {
                        for y in y0..y1 {
                            let start = (y * w + x0) * 3;
                            rgb[start..start + row_bytes]
                                .copy_from_slice(&self.prev_rgb[start..start + row_bytes]);
                        }
                    }
                }
            }
        } else {
            self.prev_rgb.copy_from_slice(&rgb[..expected]);
            self.prev_hashes = hashes;
        }

        (dirty_count, DIRTY_GRID_TILES)
    }
}

fn tile_fnv1a(rgb: &[u8], width: usize, x0: usize, y0: usize, x1: usize, y1: usize) -> u64 {
    let tile_w = x1.saturating_sub(x0);
    if tile_w == 0 || y1 <= y0 {
        return 0;
    }
    let mut hash: u64 = 0xcbf29ce484222325;
    let step_px = if tile_w > 4 { 4 } else { 1 };
    let stride = width * 3;
    for y in y0..y1 {
        let row_base = y * stride;
        let offset_px = if step_px > 1 { y % step_px } else { 0 };
        let mut x = x0 + offset_px;
        while x < x1 {
            let idx = row_base + x * 3;
            let px = ((rgb[idx] as u64) << 16)
                | ((rgb[idx + 1] as u64) << 8)
                | (rgb[idx + 2] as u64);
            hash ^= px;
            hash = hash.wrapping_mul(0x100000001b3);
            x += step_px;
        }
    }
    hash
}

/// Real-time H.264 inter-frame encoder (OpenH264) producing DeskCraft AVCC binary packets
/// natively compatible with macOS VideoToolbox & browser WebCodecs hardware decoders.
pub struct H264SoftwareEncoder {
    encoder: Option<Encoder>,
    width: usize,
    height: usize,
    fps: u32,
    bitrate_bps: u32,
    last_sps: Vec<u8>,
    last_pps: Vec<u8>,
}

impl H264SoftwareEncoder {
    pub fn new() -> Self {
        Self {
            encoder: None,
            width: 0,
            height: 0,
            fps: 30,
            bitrate_bps: 3_000_000,
            last_sps: Vec::new(),
            last_pps: Vec::new(),
        }
    }

    pub fn ensure_configured(&mut self, width: u32, height: u32, fps: u32, max_mbps: f64) -> bool {
        let w = ((width / 2) * 2).max(16) as usize;
        let h = ((height / 2) * 2).max(16) as usize;
        let f = fps.clamp(5, 60);
        let bps = (max_mbps.clamp(0.5, 30.0) * 1_000_000.0) as u32;

        if self.encoder.is_some()
            && self.width == w
            && self.height == h
            && self.fps == f
            && (self.bitrate_bps as i64 - bps as i64).abs() < 250_000
        {
            return true;
        }

        let cfg = EncoderConfig::new()
            .usage_type(UsageType::ScreenContentRealTime)
            .bitrate(BitRate::from_bps(bps))
            .max_frame_rate(FrameRate::from_hz(f as f32))
            .intra_frame_period(IntraFramePeriod::from_num_frames(f.saturating_mul(2).max(30)))
            .skip_frames(true);

        match Encoder::with_api_config(OpenH264API::from_source(), cfg) {
            Ok(mut enc) => {
                enc.force_intra_frame();
                self.encoder = Some(enc);
                self.width = w;
                self.height = h;
                self.fps = f;
                self.bitrate_bps = bps;
                self.last_sps.clear();
                self.last_pps.clear();
                true
            }
            Err(_) => {
                self.encoder = None;
                false
            }
        }
    }

    pub fn force_intra(&mut self) {
        if let Some(enc) = self.encoder.as_mut() {
            enc.force_intra_frame();
        }
    }

    pub fn encode_rgb(&mut self, rgb: &[u8], width: u32, height: u32, ts_ms: u64) -> Option<Vec<u8>> {
        let enc = self.encoder.as_mut()?;
        let w = self.width;
        let h = self.height;
        if rgb.len() < w * h * 3 {
            return None;
        }
        let rgb_slice = RgbSliceU8::new(rgb, (w, h));
        let yuv = YUVBuffer::from_rgb_source(rgb_slice);
        let bitstream = enc.encode(&yuv).ok()?;
        let frame_type = bitstream.frame_type();
        if matches!(frame_type, FrameType::Skip | FrameType::Invalid) {
            return None;
        }

        let annex_b = bitstream.to_vec();
        let nalus = split_annex_b_nalus(&annex_b);
        if nalus.is_empty() {
            return None;
        }

        let mut avcc = Vec::with_capacity(annex_b.len() + 32);
        let mut is_idr = matches!(frame_type, FrameType::IDR | FrameType::I);

        for nalu in nalus {
            if nalu.is_empty() {
                continue;
            }
            let nalu_type = nalu[0] & 0x1F;
            match nalu_type {
                7 => {
                    self.last_sps = nalu.to_vec();
                }
                8 => {
                    self.last_pps = nalu.to_vec();
                }
                5 => {
                    is_idr = true;
                    avcc.extend_from_slice(&(nalu.len() as u32).to_be_bytes());
                    avcc.extend_from_slice(nalu);
                }
                1 => {
                    avcc.extend_from_slice(&(nalu.len() as u32).to_be_bytes());
                    avcc.extend_from_slice(nalu);
                }
                _ => {}
            }
        }

        if avcc.is_empty() {
            return None;
        }

        if is_idr && !self.last_sps.is_empty() && !self.last_pps.is_empty() {
            let mut payload = Vec::with_capacity(4 + self.last_sps.len() + self.last_pps.len() + avcc.len());
            payload.extend_from_slice(&(self.last_sps.len() as u16).to_be_bytes());
            payload.extend_from_slice(&self.last_sps);
            payload.extend_from_slice(&(self.last_pps.len() as u16).to_be_bytes());
            payload.extend_from_slice(&self.last_pps);
            payload.extend_from_slice(&avcc);
            Some(encode_video_packet(FRAME_TYPE_H264_KEY, width, height, ts_ms, &payload))
        } else if self.last_sps.is_empty() || self.last_pps.is_empty() {
            self.force_intra();
            None
        } else {
            Some(encode_video_packet(FRAME_TYPE_H264_DELTA, width, height, ts_ms, &avcc))
        }
    }
}

/// Splits an Annex-B H.264 bitstream (00 00 01 or 00 00 00 01 start codes) into raw NAL units.
pub fn split_annex_b_nalus(data: &[u8]) -> Vec<&[u8]> {
    let mut starts: Vec<(usize, usize)> = Vec::new();
    let mut i = 0;
    while i + 3 <= data.len() {
        if data[i] == 0 && data[i + 1] == 0 {
            if i + 4 <= data.len() && data[i + 2] == 0 && data[i + 3] == 1 {
                starts.push((i, i + 4));
                i += 4;
                continue;
            } else if data[i + 2] == 1 {
                starts.push((i, i + 3));
                i += 3;
                continue;
            }
        }
        i += 1;
    }
    let mut out = Vec::with_capacity(starts.len());
    for idx in 0..starts.len() {
        let nalu_start = starts[idx].1;
        let nalu_end = if idx + 1 < starts.len() { starts[idx + 1].0 } else { data.len() };
        if nalu_start < nalu_end {
            out.push(&data[nalu_start..nalu_end]);
        }
    }
    out
}

/// Fast strided FNV-1a pixel fingerprint for zero-traffic static-screen skip.
pub fn fast_frame_fingerprint(rgba: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    let step = 256; // sample 1 pixel every 64 RGBA pixels (~0.1ms for 1080p!)
    let mut i = 0;
    while i + 4 <= rgba.len() {
        let word = u32::from_le_bytes([rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3]]) as u64;
        hash ^= word;
        hash = hash.wrapping_mul(0x100000001b3);
        i += step;
    }
    hash
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_openh264_encodes_keyframe_packet() {
        let mut enc = H264SoftwareEncoder::new();
        assert!(enc.ensure_configured(320, 180, 30, 2.0));
        let rgb = vec![128u8; 320 * 180 * 3];
        let pkt = enc.encode_rgb(&rgb, 320, 180, 1000).expect("should emit H.264 IDR packet");
        assert_eq!(pkt[0], 0xDC);
        assert_eq!(pkt[1], FRAME_TYPE_H264_KEY);
        assert!(pkt.len() > 24);
    }

    #[test]
    fn test_static_fingerprint_detects_change() {
        let mut buf = vec![42u8; 4096];
        let h1 = fast_frame_fingerprint(&buf);
        let h2 = fast_frame_fingerprint(&buf);
        assert_eq!(h1, h2);
        buf[512] = 99;
        let h3 = fast_frame_fingerprint(&buf);
        assert_ne!(h1, h3);
    }

    #[test]
    fn test_dirty_grid_detects_local_edit_and_stabilizes_static_tiles() {
        let w = 320u32;
        let h = 180u32;
        let base_frame = vec![128u8; (w * h * 3) as usize];
        let mut tracker = DirtyGridTracker::new();

        // Frame 1: cold start marks all 48 tiles dirty
        let mut f1 = base_frame.clone();
        assert_eq!(tracker.process(&mut f1, w, h), (48, 48));

        // Frame 2: identical frame -> 0 dirty tiles (skip encoding)
        let mut f2 = base_frame.clone();
        assert_eq!(tracker.process(&mut f2, w, h), (0, 48));

        // Frame 3: local 16x16 edit inside tile (col=0, row=0) + sub-sample micro-jitter in static tile (col=5, row=3)
        let mut f3 = base_frame.clone();
        for y in 4..20usize {
            for x in 4..20usize {
                let idx = (y * w as usize + x) * 3;
                f3[idx] = 250;
                f3[idx + 1] = 240;
                f3[idx + 2] = 230;
            }
        }
        // Static tile (col=5, row=3) spans x=200..240, y=90..120.
        // At y=91 (y % 4 == 3), sampled pixels are x=203, 207, ...; x=201 is unsampled micro-jitter.
        let jitter_idx = (91 * w as usize + 201) * 3;
        f3[jitter_idx] = 134;
        f3[jitter_idx + 1] = 122;

        let (dirty, total) = tracker.process(&mut f3, w, h);
        assert_eq!(total, 48);
        assert_eq!(dirty, 1, "only tile (0,0) should be marked dirty");

        // Edited tile keeps new pixels
        let edited_idx = (10 * w as usize + 10) * 3;
        assert_eq!(f3[edited_idx], 250);

        // Static tile micro-jitter is restored to prev_rgb (Temporal Denoise)
        assert_eq!(f3[jitter_idx], 128);
        assert_eq!(f3[jitter_idx + 1], 128);
    }
}
