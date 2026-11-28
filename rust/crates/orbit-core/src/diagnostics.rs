use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use chrono::Utc;
use parking_lot::Mutex;

const MAX_LOG_BYTES: u64 = 2 * 1024 * 1024;

pub struct DiagnosticLog {
    path: PathBuf,
    lock: Mutex<()>,
}

impl DiagnosticLog {
    pub fn new(app_data_dir: &Path) -> Self {
        let _ = fs::create_dir_all(app_data_dir);
        Self {
            path: app_data_dir.join("diagnostics.log"),
            lock: Mutex::new(()),
        }
    }

    pub fn write(&self, scope: &str, message: &str) {
        let _guard = self.lock.lock();
        if let Ok(meta) = fs::metadata(&self.path) {
            if meta.len() >= MAX_LOG_BYTES {
                let backup = self.path.with_extension("log.1");
                let _ = fs::rename(&self.path, backup);
            }
        }
        let sanitized = scrub_secrets(message);
        if let Ok(mut file) = OpenOptions::new().create(true).append(true).open(&self.path) {
            let _ = writeln!(file, "[{}] [{}] {}", Utc::now().to_rfc3339(), scope, sanitized);
        }
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

fn scrub_secrets(input: &str) -> String {
    input
        .replace('\r', " ")
        .replace('\n', " ")
        .chars()
        .take(2048)
        .collect()
}
