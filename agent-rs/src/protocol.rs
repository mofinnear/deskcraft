use serde::{Deserialize, Serialize};

pub const DESKCRAFT_FRAME_MAGIC: u8 = 0xDC;
pub const FRAME_TYPE_H264_KEY: u8 = 0x01;
pub const FRAME_TYPE_H264_DELTA: u8 = 0x02;
pub const FRAME_TYPE_JPEG: u8 = 0x03;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct StreamQualityConfig {
    #[serde(default = "default_resolution")]
    pub resolution: String, // "original", "1080p", "720p", "540p"
    #[serde(default = "default_fps")]
    pub fps: u32,
    #[serde(default = "default_bitrate")]
    pub max_bitrate_mbps: f64,
    #[serde(default = "default_codec")]
    pub codec: String, // "h264" or "jpeg"
    #[serde(default = "default_jpeg_quality")]
    pub jpeg_quality: f64,
    #[serde(default = "default_true")]
    pub clipboard_sync: bool,
    #[serde(default)]
    pub display_index: usize,
}

fn default_resolution() -> String { "720p".to_string() }
fn default_fps() -> u32 { 30 }
fn default_bitrate() -> f64 { 3.0 }
fn default_codec() -> String { "h264".to_string() }
fn default_jpeg_quality() -> f64 { 0.72 }
fn default_true() -> bool { true }

impl Default for StreamQualityConfig {
    fn default() -> Self {
        Self {
            resolution: default_resolution(),
            fps: default_fps(),
            max_bitrate_mbps: default_bitrate(),
            codec: default_codec(),
            jpeg_quality: default_jpeg_quality(),
            clipboard_sync: true,
            display_index: 0,
        }
    }
}

impl StreamQualityConfig {
    pub fn target_size(&self, src_w: u32, src_h: u32) -> (u32, u32) {
        let max_h = match self.resolution.as_str() {
            "1080p" => Some(1080u32),
            "720p" => Some(720u32),
            "540p" => Some(540u32),
            _ => None,
        };
        let sw = src_w.max(2);
        let sh = src_h.max(2);
        if let Some(mh) = max_h {
            if sh > mh {
                let scale = mh as f64 / sh as f64;
                let tw = (((sw as f64 * scale) as u32) / 2 * 2).max(2);
                let th = (mh / 2 * 2).max(2);
                return (tw, th);
            }
        }
        ((sw / 2 * 2).max(2), (sh / 2 * 2).max(2))
    }

    /// Computes JPEG quality (25..90) tuned to respect the user's max_bitrate_mbps and target fps.
    pub fn effective_jpeg_quality(&self, current_quality: u8, last_frame_bytes: usize) -> u8 {
        let fps = self.fps.clamp(5, 60) as f64;
        let budget_bytes_per_frame = (self.max_bitrate_mbps.clamp(1.0, 30.0) * 1_000_000.0 / 8.0) / fps;
        let base = (self.jpeg_quality.clamp(0.3, 0.92) * 100.0) as u8;
        if last_frame_bytes == 0 {
            return base;
        }
        let ratio = last_frame_bytes as f64 / budget_bytes_per_frame.max(8_000.0);
        if ratio > 1.25 {
            current_quality.saturating_sub(8).max(28)
        } else if ratio > 1.05 {
            current_quality.saturating_sub(3).max(32)
        } else if ratio < 0.70 && current_quality < base {
            (current_quality + 3).min(base)
        } else {
            current_quality.clamp(28, base)
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DisplayDescriptor {
    pub index: usize,
    pub name: String,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ControlEnvelope {
    #[serde(rename = "type")]
    pub msg_type: String,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub pin: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub client_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub host_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ok: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub device_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trust_token: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trust_device: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub trusted_paired: Option<bool>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub config: Option<StreamQualityConfig>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub displays: Option<Vec<DisplayDescriptor>>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub y: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub button: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub action: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delta_x: Option<f64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub delta_y: Option<f64>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub key_code: Option<i32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub key: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub code: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub is_down: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shift: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ctrl: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub alt: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub meta: Option<bool>,

    #[serde(skip_serializing_if = "Option::is_none")]
    pub text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub ts: Option<u64>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TrustedDeviceRecord {
    pub device_id: String,
    pub device_name: String,
    pub token_hash: String,
    pub paired_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct TrustedDeviceSummary {
    pub device_id: String,
    pub device_name: String,
    pub paired_at: u64,
}

/// Encodes a binary video frame matching DeskCraft macOS & WebClient wire format:
/// [0xDC][frame_type][width:4 BE][height:4 BE][timestamp_ms:8 BE][payload]
pub fn encode_video_packet(frame_type: u8, width: u32, height: u32, ts_ms: u64, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(18 + payload.len());
    out.push(DESKCRAFT_FRAME_MAGIC);
    out.push(frame_type);
    out.extend_from_slice(&width.to_be_bytes());
    out.extend_from_slice(&height.to_be_bytes());
    out.extend_from_slice(&ts_ms.to_be_bytes());
    out.extend_from_slice(payload);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_binary_packet_header() {
        let pkt = encode_video_packet(FRAME_TYPE_JPEG, 1920, 1080, 987654321, b"JPEGDATA");
        assert_eq!(pkt[0], 0xDC);
        assert_eq!(pkt[1], 0x03);
        assert_eq!(u32::from_be_bytes(pkt[2..6].try_into().unwrap()), 1920);
        assert_eq!(u32::from_be_bytes(pkt[6..10].try_into().unwrap()), 1080);
        assert_eq!(u64::from_be_bytes(pkt[10..18].try_into().unwrap()), 987654321);
        assert_eq!(&pkt[18..], b"JPEGDATA");
    }

    #[test]
    fn test_resolution_scaling() {
        let mut cfg = StreamQualityConfig::default();
        cfg.resolution = "720p".into();
        assert_eq!(cfg.target_size(2560, 1440), (1280, 720));
        cfg.resolution = "original".into();
        assert_eq!(cfg.target_size(1920, 1080), (1920, 1080));
    }

    #[test]
    fn test_adaptive_bitrate_quality() {
        let cfg = StreamQualityConfig {
            fps: 30,
            max_bitrate_mbps: 4.0,
            jpeg_quality: 0.80,
            ..Default::default()
        };
        // Budget = 4 Mbps / 8 / 30 = 16,666 bytes/frame. A 50 KB frame should lower quality.
        let q = cfg.effective_jpeg_quality(75, 50_000);
        assert!(q < 75);
    }

    #[test]
    fn test_control_json_roundtrip() {
        let env = ControlEnvelope {
            msg_type: "clipboard_sync".into(),
            text: Some("Hello DeskCraft".into()),
            ..Default::default()
        };
        let s = serde_json::to_string(&env).unwrap();
        let back: ControlEnvelope = serde_json::from_str(&s).unwrap();
        assert_eq!(back.msg_type, "clipboard_sync");
        assert_eq!(back.text.as_deref(), Some("Hello DeskCraft"));
    }
}
