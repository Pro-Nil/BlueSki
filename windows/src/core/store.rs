//! Small JSON files in Blueski's own folder.
use serde::{de::DeserializeOwned, Serialize};
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

pub fn now() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// A practically unique name for a saved item.
pub fn id() -> String {
    use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
    static N: AtomicU64 = AtomicU64::new(0);
    let t = SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_nanos() as u64);
    format!("{t:x}-{:x}", N.fetch_add(1, Relaxed))
}

pub struct File(PathBuf);

impl File {
    pub fn new(dir: &Path, name: &str) -> Self {
        Self(dir.join(name))
    }
    pub fn load<T: DeserializeOwned + Default>(&self) -> T {
        std::fs::read_to_string(&self.0).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
    }
    /// Written beside the old file first, so a crash cannot leave half of one.
    pub fn save(&self, v: &impl Serialize) -> Result<(), String> {
        let write = || -> std::io::Result<()> {
            if let Some(d) = self.0.parent() {
                std::fs::create_dir_all(d)?;
            }
            let tmp = self.0.with_extension("tmp");
            std::fs::write(&tmp, serde_json::to_string_pretty(v)?)?;
            std::fs::rename(tmp, &self.0)
        };
        write().map_err(|e| format!("That couldn’t be saved: {e}"))
    }
}
