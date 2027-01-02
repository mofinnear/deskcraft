use crate::protocol::{TrustedDeviceRecord, TrustedDeviceSummary};
use rand::RngCore;
use sha2::{Digest, Sha256};
use std::{
    fs,
    path::{Path, PathBuf},
    sync::Mutex,
    time::{SystemTime, UNIX_EPOCH},
};

pub fn default_trust_store_path() -> Option<PathBuf> {
    #[cfg(target_os = "windows")]
    {
        let local = std::env::var_os("LOCALAPPDATA")?;
        if local.is_empty() {
            return None;
        }
        Some(PathBuf::from(local).join("DeskCraft").join("trusted_devices.json"))
    }
    #[cfg(target_os = "macos")]
    {
        let home = std::env::var_os("HOME")?;
        if home.is_empty() {
            return None;
        }
        Some(
            PathBuf::from(home)
                .join("Library")
                .join("Application Support")
                .join("DeskCraft")
                .join("trusted_devices.json"),
        )
    }
    #[cfg(all(unix, not(target_os = "macos")))]
    {
        if let Some(xdg) = std::env::var_os("XDG_CONFIG_HOME") {
            if !xdg.is_empty() {
                return Some(PathBuf::from(xdg).join("deskcraft").join("trusted_devices.json"));
            }
        }
        let home = std::env::var_os("HOME")?;
        if home.is_empty() {
            return None;
        }
        Some(
            PathBuf::from(home)
                .join(".config")
                .join("deskcraft")
                .join("trusted_devices.json"),
        )
    }
}

pub fn sha256_hex(input: &str) -> String {
    let digest = Sha256::digest(input.as_bytes());
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn constant_time_hex_eq(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    if ab.is_empty() || ab.len() != bb.len() {
        return false;
    }
    let mut diff: u8 = 0;
    for (&x, &y) in ab.iter().zip(bb.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

fn now_unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn generate_random_hex_token() -> String {
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    let mut out = String::with_capacity(64);
    for b in bytes {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

pub struct TrustStore {
    path: Option<PathBuf>,
    records: Mutex<Vec<TrustedDeviceRecord>>,
}

impl TrustStore {
    pub fn load_default() -> Self {
        Self::load_at(default_trust_store_path())
    }

    pub fn load_at(path: Option<PathBuf>) -> Self {
        let initial = path
            .as_deref()
            .and_then(read_records_from_disk)
            .unwrap_or_default();
        Self {
            path,
            records: Mutex::new(initial),
        }
    }

    pub fn verify(&self, device_id: &str, trust_token: &str) -> bool {
        let did = device_id.trim();
        let tok = trust_token.trim();
        if did.is_empty() || tok.is_empty() {
            return false;
        }
        let supplied_hash = sha256_hex(tok);
        let guard = self.records.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .iter()
            .find(|r| r.device_id == did)
            .map(|r| constant_time_hex_eq(&r.token_hash, &supplied_hash))
            .unwrap_or(false)
    }

    pub fn pair(&self, device_id: &str, device_name: &str) -> Result<String, String> {
        let did = device_id.trim();
        if did.is_empty() {
            return Err("empty device_id".into());
        }
        let clean_name = {
            let n = device_name.trim();
            if n.is_empty() { "Client".to_string() } else { n.to_string() }
        };
        let token = generate_random_hex_token();
        let record = TrustedDeviceRecord {
            device_id: did.to_string(),
            device_name: clean_name,
            token_hash: sha256_hex(&token),
            paired_at: now_unix_secs(),
        };

        let mut guard = self.records.lock().unwrap_or_else(|e| e.into_inner());
        let mut next = guard.clone();
        next.retain(|r| r.device_id != did);
        next.push(record);
        if let Some(ref p) = self.path {
            save_records_to_disk(p, &next)?;
        }
        *guard = next;
        Ok(token)
    }

    pub fn list(&self) -> Vec<TrustedDeviceSummary> {
        let guard = self.records.lock().unwrap_or_else(|e| e.into_inner());
        let mut out: Vec<TrustedDeviceSummary> = guard
            .iter()
            .map(|r| TrustedDeviceSummary {
                device_id: r.device_id.clone(),
                device_name: r.device_name.clone(),
                paired_at: r.paired_at,
            })
            .collect();
        out.sort_by(|a, b| b.paired_at.cmp(&a.paired_at));
        out
    }

    pub fn revoke(&self, device_id: &str) -> bool {
        let did = device_id.trim();
        if did.is_empty() {
            return false;
        }
        let mut guard = self.records.lock().unwrap_or_else(|e| e.into_inner());
        let before = guard.len();
        guard.retain(|r| r.device_id != did);
        let removed = guard.len() < before;
        if removed {
            if let Some(ref p) = self.path {
                let _ = save_records_to_disk(p, &guard);
            }
        }
        removed
    }
}

fn read_records_from_disk(path: &Path) -> Option<Vec<TrustedDeviceRecord>> {
    let raw = fs::read_to_string(path).ok()?;
    serde_json::from_str::<Vec<TrustedDeviceRecord>>(&raw).ok()
}

fn save_records_to_disk(path: &Path, records: &[TrustedDeviceRecord]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).map_err(|e| format!("create_dir_all failed: {e}"))?;
    }
    let json = serde_json::to_string_pretty(records).map_err(|e| format!("serialize failed: {e}"))?;
    let rand_suffix: u64 = rand::thread_rng().next_u64();
    let file_name = path
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("trusted_devices.json");
    let tmp_path = path.with_file_name(format!(
        "{file_name}.tmp.{}.{:016x}",
        std::process::id(),
        rand_suffix
    ));
    fs::write(&tmp_path, &json).map_err(|e| format!("write tmp failed: {e}"))?;
    if let Err(rename_err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(format!("rename tmp failed: {rename_err}"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_trust_store_pair_verify_and_revoke() {
        let tmp_dir = std::env::temp_dir().join(format!(
            "deskcraft_trust_test_{}_{}",
            std::process::id(),
            now_unix_secs()
        ));
        let store_path = tmp_dir.join("trusted_devices.json");
        let _ = fs::remove_dir_all(&tmp_dir);

        let store = TrustStore::load_at(Some(store_path.clone()));
        assert!(store.list().is_empty());

        let token = store.pair("dev-mac-001", "MacBook Pro").expect("pair");
        assert_eq!(token.len(), 64);
        assert!(store.verify("dev-mac-001", &token));
        assert!(!store.verify("dev-mac-001", "wrong-token"));
        assert!(!store.verify("unknown-device", &token));

        // Verify plaintext token is NEVER persisted on disk
        let raw_json = fs::read_to_string(&store_path).expect("read json");
        assert!(!raw_json.contains(&token));
        assert!(raw_json.contains(&sha256_hex(&token)));

        // Reload from disk and verify persistence
        let reloaded = TrustStore::load_at(Some(store_path.clone()));
        assert!(reloaded.verify("dev-mac-001", &token));
        let listed = reloaded.list();
        assert_eq!(listed.len(), 1);
        assert_eq!(listed[0].device_id, "dev-mac-001");
        assert_eq!(listed[0].device_name, "MacBook Pro");

        // Revoke
        assert!(reloaded.revoke("dev-mac-001"));
        assert!(!reloaded.revoke("dev-mac-001"));
        assert!(!reloaded.verify("dev-mac-001", &token));
        assert!(reloaded.list().is_empty());

        let reloaded2 = TrustStore::load_at(Some(store_path.clone()));
        assert!(!reloaded2.verify("dev-mac-001", &token));
        assert!(reloaded2.list().is_empty());

        let _ = fs::remove_dir_all(&tmp_dir);
    }
}
