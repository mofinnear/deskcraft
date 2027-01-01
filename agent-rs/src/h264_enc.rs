use crate::protocol::{encode_video_packet, FRAME_TYPE_H264_DELTA, FRAME_TYPE_H264_KEY};
use openh264::{
    encoder::{BitRate, Encoder, EncoderConfig, FrameRate, FrameType, IntraFramePeriod},
    formats::{RgbSliceU8, YUVBuffer},
    OpenH264API,
};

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
            .bitrate(BitRate::from_bps(bps))
            .max_frame_rate(FrameRate::from_hz(f as f32))
            .intra_frame_period(IntraFramePeriod::from_num_frames(f.saturating_mul(2).max(30)))
            .skip_frames(true);

        match Encoder::with_api_config(OpenH264API::from_source(), cfg) {
            Ok(enc) => {
                self.encoder = Some(enc);
                self.width = w;
                self.height = h;
                self.fps = f;
                self.bitrate_bps = bps;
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
}
