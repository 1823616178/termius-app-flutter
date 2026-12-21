//! Streaming terminal session recorder supporting asciinema v2 (`.cast`)
//! and ANSI-stripped plain text (`.txt`) logs.

use std::fs::File;
use std::io::{BufWriter, Write};
use std::path::PathBuf;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum RecordingFormat {
    Cast,
    Txt,
}

impl RecordingFormat {
    pub fn parse(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "txt" | "text" | "log" => Self::Txt,
            _ => Self::Cast,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RecordingStatus {
    pub active: bool,
    pub path: String,
    pub format: RecordingFormat,
    pub bytes_written: u64,
    pub started_at_ms: i64,
}

pub struct SessionRecorder {
    path: PathBuf,
    format: RecordingFormat,
    writer: BufWriter<File>,
    started: Instant,
    started_at_ms: i64,
    bytes_written: u64,
    ansi_state: AnsiStripState,
    cast_pending_utf8: Vec<u8>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum AnsiStripState {
    Normal,
    Esc,
    Csi,
    Osc,
    OscEsc,
}

impl SessionRecorder {
    pub fn start(
        path: PathBuf,
        format: RecordingFormat,
        cols: u16,
        rows: u16,
        title: &str,
    ) -> Result<Self, String> {
        if let Some(parent) = path.parent().filter(|p| !p.as_os_str().is_empty()) {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("无法创建录制目录: {e}"))?;
        }
        let file = File::create(&path).map_err(|e| format!("无法创建录制文件: {e}"))?;
        let mut writer = BufWriter::new(file);
        let now_secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let started_at_ms = (now_secs as i64) * 1000;
        let mut bytes_written = 0u64;

        if format == RecordingFormat::Cast {
            let header = serde_json::json!({
                "version": 2,
                "width": cols.max(2),
                "height": rows.max(1),
                "timestamp": now_secs,
                "title": title,
            });
            let line = format!("{header}\n");
            writer
                .write_all(line.as_bytes())
                .map_err(|e| format!("写入录制文件头失败: {e}"))?;
            let _ = writer.flush();
            bytes_written += line.len() as u64;
        }

        Ok(Self {
            path,
            format,
            writer,
            started: Instant::now(),
            started_at_ms,
            bytes_written,
            ansi_state: AnsiStripState::Normal,
            cast_pending_utf8: Vec::new(),
        })
    }

    pub fn write_output(&mut self, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        match self.format {
            RecordingFormat::Cast => {
                self.cast_pending_utf8.extend_from_slice(bytes);
                self.drain_cast_pending(false);
            }
            RecordingFormat::Txt => {
                let cleaned = strip_ansi_stream(bytes, &mut self.ansi_state);
                if !cleaned.is_empty() && self.writer.write_all(&cleaned).is_ok() {
                    self.bytes_written = self.bytes_written.saturating_add(cleaned.len() as u64);
                }
            }
        }
    }

    pub fn flush(&mut self) {
        let _ = self.writer.flush();
    }

    fn write_cast_text(&mut self, text: &str) {
        if text.is_empty() {
            return;
        }
        let elapsed = (self.started.elapsed().as_secs_f64() * 1000.0).round() / 1000.0;
        if let Ok(encoded) = serde_json::to_string(text) {
            let line = format!("[{elapsed:.3},\"o\",{encoded}]\n");
            if self.writer.write_all(line.as_bytes()).is_ok() {
                self.bytes_written = self.bytes_written.saturating_add(line.len() as u64);
            }
        }
    }

    /// PTY reads can split one Unicode scalar value across calls. Keep an
    /// incomplete suffix until the next read instead of emitting U+FFFD.
    fn drain_cast_pending(&mut self, flush_incomplete: bool) {
        loop {
            if self.cast_pending_utf8.is_empty() {
                return;
            }

            let next = match std::str::from_utf8(&self.cast_pending_utf8) {
                Ok(text) => Some((text.to_owned(), self.cast_pending_utf8.len())),
                Err(error) if error.valid_up_to() > 0 => {
                    let end = error.valid_up_to();
                    let text = String::from_utf8(self.cast_pending_utf8[..end].to_vec())
                        .expect("valid UTF-8 prefix");
                    Some((text, end))
                }
                Err(error) => match error.error_len() {
                    Some(error_len) => {
                        let end = error_len.min(self.cast_pending_utf8.len()).max(1);
                        Some((
                            String::from_utf8_lossy(&self.cast_pending_utf8[..end]).into_owned(),
                            end,
                        ))
                    }
                    None if flush_incomplete => Some((
                        String::from_utf8_lossy(&self.cast_pending_utf8).into_owned(),
                        self.cast_pending_utf8.len(),
                    )),
                    None => None,
                },
            };

            let Some((text, consumed)) = next else {
                return;
            };
            self.cast_pending_utf8.drain(..consumed);
            self.write_cast_text(&text);
        }
    }

    pub fn status(&self, active: bool) -> RecordingStatus {
        RecordingStatus {
            active,
            path: self.path.to_string_lossy().into_owned(),
            format: self.format,
            bytes_written: self.bytes_written,
            started_at_ms: self.started_at_ms,
        }
    }
}

impl Drop for SessionRecorder {
    fn drop(&mut self) {
        if self.format == RecordingFormat::Cast {
            self.drain_cast_pending(true);
        }
        let _ = self.writer.flush();
    }
}

fn strip_ansi_stream(input: &[u8], state: &mut AnsiStripState) -> Vec<u8> {
    let mut out = Vec::with_capacity(input.len());
    for &b in input {
        match *state {
            AnsiStripState::Normal => match b {
                0x1B => *state = AnsiStripState::Esc,
                b'\r' => {} // normalize CRLF to LF for clean text logs
                _ => out.push(b),
            },
            AnsiStripState::Esc => match b {
                b'[' => *state = AnsiStripState::Csi,
                b']' => *state = AnsiStripState::Osc,
                b'(' | b')' | b'*' | b'+' => *state = AnsiStripState::Normal,
                _ => *state = AnsiStripState::Normal,
            },
            AnsiStripState::Csi => {
                if (0x40..=0x7E).contains(&b) {
                    *state = AnsiStripState::Normal;
                }
            }
            AnsiStripState::Osc => match b {
                0x07 => *state = AnsiStripState::Normal,
                0x1B => *state = AnsiStripState::OscEsc,
                _ => {}
            },
            AnsiStripState::OscEsc => {
                *state = AnsiStripState::Normal;
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn records_asciinema_v2_and_plain_text_cleanly() {
        let dir = std::env::temp_dir().join(format!("orbit_rec_{}", std::process::id()));
        let cast_path = dir.join("demo.cast");
        {
            let mut rec = SessionRecorder::start(
                cast_path.clone(),
                RecordingFormat::Cast,
                120,
                36,
                "prod-box",
            )
            .unwrap();
            rec.write_output(b"\x1b[32mhello\x1b[0m\r\n");
            rec.flush();
            assert!(rec.status(true).bytes_written > 0);
        }
        let content = std::fs::read_to_string(&cast_path).unwrap();
        let lines: Vec<&str> = content.lines().collect();
        assert_eq!(lines.len(), 2);
        assert!(lines[0].contains("\"version\":2"));
        assert!(lines[0].contains("\"width\":120"));
        assert!(lines[1].contains("\"o\""));
        assert!(lines[1].contains("hello"));

        let txt_path = dir.join("demo.txt");
        {
            let mut rec = SessionRecorder::start(
                txt_path.clone(),
                RecordingFormat::Txt,
                80,
                24,
                "prod-box",
            )
            .unwrap();
            rec.write_output(b"\x1b[1;33mWARN:\x1b[0m \x1b]7;file://h/tmp\x07disk full\r\n");
            rec.flush();
        }
        let txt = std::fs::read_to_string(&txt_path).unwrap();
        assert_eq!(txt, "WARN: disk full\n");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn preserves_utf8_codepoints_split_across_output_chunks() {
        let dir = std::env::temp_dir().join(format!("orbit_rec_utf8_{}", std::process::id()));
        let path = dir.join("split.cast");
        {
            let mut rec = SessionRecorder::start(path.clone(), RecordingFormat::Cast, 80, 24, "utf8")
                .unwrap();
            let bytes = "中文".as_bytes();
            rec.write_output(&bytes[..2]);
            rec.write_output(&bytes[2..]);
        }
        let content = std::fs::read_to_string(&path).unwrap();
        assert!(content.contains("中文"));
        assert!(!content.contains('�'));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
