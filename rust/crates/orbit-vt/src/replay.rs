//! asciinema v2 (`.cast`) parsing for the built-in session replayer.
//!
//! Recordings are captured *before* VT parsing (see `HeadlessTerminal::advance_stream`),
//! so a cast file holds the raw PTY byte stream including ANSI sequences.
//! Replaying therefore means feeding those bytes back into a headless terminal
//! rather than printing text line by line.

use serde_json::Value;

/// One recorded output chunk at a relative timestamp (seconds from start).
#[derive(Debug, Clone, PartialEq)]
pub struct CastEvent {
    pub at: f64,
    pub bytes: Vec<u8>,
}

/// A parsed recording, ready to be replayed into a `HeadlessTerminal`.
#[derive(Debug, Clone, PartialEq)]
pub struct CastRecording {
    pub cols: u16,
    pub rows: u16,
    pub title: String,
    pub timestamp: i64,
    pub duration: f64,
    pub events: Vec<CastEvent>,
    /// Lines that could not be parsed (truncated tail after a crash, foreign
    /// event kinds). Kept so the UI can warn instead of silently dropping data.
    pub skipped_lines: usize,
}

impl CastRecording {
    /// Total recorded output bytes, used to bound seek work.
    pub fn total_bytes(&self) -> usize {
        self.events.iter().map(|e| e.bytes.len()).sum()
    }

    /// Number of events at or before `position_sec`.
    pub fn event_index_at(&self, position_sec: f64) -> usize {
        let target = if position_sec.is_finite() {
            position_sec.max(0.0)
        } else {
            0.0
        };
        // Events are ordered by time; partition_point keeps seek O(log n).
        self.events.partition_point(|e| e.at <= target)
    }

    /// Timestamp of the first event strictly after `position_sec`, if any.
    /// The playback clock uses it to cross event boundaries exactly.
    pub fn next_event_at(&self, position_sec: f64) -> Option<f64> {
        self.events.get(self.event_index_at(position_sec)).map(|e| e.at)
    }
}

/// Parses asciinema v2 text. Malformed lines are skipped rather than failing
/// the whole file, because an interrupted recording leaves a partial tail.
pub fn parse_cast(text: &str) -> Result<CastRecording, String> {
    let mut lines = text.lines();
    let header_line = lines
        .next()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .ok_or_else(|| "录制文件为空".to_string())?;
    let header: Value = serde_json::from_str(header_line)
        .map_err(|e| format!("录制文件头解析失败: {e}"))?;
    let version = header.get("version").and_then(Value::as_u64).unwrap_or(0);
    if version != 2 {
        return Err(format!("仅支持 asciinema v2 录制文件，当前版本: {version}"));
    }

    let cols = header
        .get("width")
        .and_then(Value::as_u64)
        .unwrap_or(80)
        .clamp(2, 1000) as u16;
    let rows = header
        .get("height")
        .and_then(Value::as_u64)
        .unwrap_or(24)
        .clamp(1, 1000) as u16;
    let title = header
        .get("title")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_owned();
    let timestamp = header.get("timestamp").and_then(Value::as_i64).unwrap_or(0);

    let mut events = Vec::new();
    let mut skipped_lines = 0usize;
    let mut last_at = 0.0f64;
    for line in lines {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        let Ok(Value::Array(items)) = serde_json::from_str::<Value>(line) else {
            skipped_lines += 1;
            continue;
        };
        if items.len() < 3 {
            skipped_lines += 1;
            continue;
        }
        // Only output events carry terminal bytes; input/resize markers are ignored.
        if items[1].as_str() != Some("o") {
            continue;
        }
        let Some(at) = items[0].as_f64().filter(|v| v.is_finite() && *v >= 0.0) else {
            skipped_lines += 1;
            continue;
        };
        let Some(data) = items[2].as_str() else {
            skipped_lines += 1;
            continue;
        };
        if data.is_empty() {
            continue;
        }
        // A clock adjustment during recording can emit an out-of-order stamp;
        // clamping keeps the timeline monotonic without dropping output.
        let at = at.max(last_at);
        last_at = at;
        events.push(CastEvent {
            at,
            bytes: data.as_bytes().to_vec(),
        });
    }

    if events.is_empty() {
        return Err("录制文件中没有可回放的输出事件".to_string());
    }
    let duration = events.last().map(|e| e.at).unwrap_or(0.0);

    Ok(CastRecording {
        cols,
        rows,
        title,
        timestamp,
        duration,
        events,
        skipped_lines,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_header_and_relative_timestamps() {
        let text = "{\"version\":2,\"width\":120,\"height\":36,\"timestamp\":1700000000,\"title\":\"prod\"}\n\
                    [0.000,\"o\",\"hello\"]\n\
                    [1.500,\"o\",\"\\u001b[32mworld\\u001b[0m\"]\n";
        let rec = parse_cast(text).unwrap();
        assert_eq!(rec.cols, 120);
        assert_eq!(rec.rows, 36);
        assert_eq!(rec.title, "prod");
        assert_eq!(rec.timestamp, 1700000000);
        assert_eq!(rec.events.len(), 2);
        assert_eq!(rec.duration, 1.5);
        assert_eq!(rec.events[0].bytes, b"hello");
        assert_eq!(rec.events[1].bytes, b"\x1b[32mworld\x1b[0m");
        assert_eq!(rec.skipped_lines, 0);
        assert_eq!(rec.total_bytes(), 5 + 14);
    }

    #[test]
    fn ignores_non_output_events_and_tolerates_truncated_tail() {
        let text = "{\"version\":2,\"width\":80,\"height\":24}\n\
                    [0.100,\"i\",\"typed\"]\n\
                    [0.200,\"o\",\"ok\"]\n\
                    [0.300,\"r\",\"80x24\"]\n\
                    [0.400,\"o\",\"trunc";
        let rec = parse_cast(text).unwrap();
        assert_eq!(rec.events.len(), 1);
        assert_eq!(rec.events[0].bytes, b"ok");
        assert_eq!(rec.skipped_lines, 1);
    }

    #[test]
    fn keeps_utf8_output_intact() {
        let text = "{\"version\":2,\"width\":80,\"height\":24}\n[0.000,\"o\",\"中文\"]\n";
        let rec = parse_cast(text).unwrap();
        assert_eq!(rec.events[0].bytes, "中文".as_bytes());
    }

    #[test]
    fn clamps_out_of_order_timestamps_to_keep_timeline_monotonic() {
        let text = "{\"version\":2,\"width\":80,\"height\":24}\n\
                    [2.000,\"o\",\"a\"]\n\
                    [1.000,\"o\",\"b\"]\n";
        let rec = parse_cast(text).unwrap();
        assert_eq!(rec.events[1].at, 2.0);
        assert_eq!(rec.duration, 2.0);
    }

    #[test]
    fn locates_event_boundary_for_seeking() {
        let text = "{\"version\":2,\"width\":80,\"height\":24}\n\
                    [0.000,\"o\",\"a\"]\n\
                    [1.000,\"o\",\"b\"]\n\
                    [2.000,\"o\",\"c\"]\n";
        let rec = parse_cast(text).unwrap();
        // A 0.000 event belongs to the very first frame, even for a clamped
        // negative seek target.
        assert_eq!(rec.event_index_at(-5.0), 1);
        assert_eq!(rec.event_index_at(0.0), 1);
        assert_eq!(rec.event_index_at(0.999), 1);
        assert_eq!(rec.event_index_at(1.0), 2);
        assert_eq!(rec.event_index_at(99.0), 3);
        assert_eq!(rec.next_event_at(0.0), Some(1.0));
        assert_eq!(rec.next_event_at(0.999), Some(1.0));
        assert_eq!(rec.next_event_at(1.0), Some(2.0));
        assert_eq!(rec.next_event_at(2.0), None);
        assert_eq!(rec.next_event_at(99.0), None);
    }

    #[test]
    fn rejects_empty_unsupported_and_output_less_files() {
        assert!(parse_cast("").is_err());
        assert!(parse_cast("{\"version\":1,\"width\":80,\"height\":24}\n").is_err());
        assert!(parse_cast("not json\n").is_err());
        assert!(parse_cast("{\"version\":2,\"width\":80,\"height\":24}\n[0.1,\"i\",\"x\"]\n").is_err());
    }

    #[test]
    fn falls_back_to_default_geometry_when_header_omits_it() {
        let rec = parse_cast("{\"version\":2}\n[0.000,\"o\",\"x\"]\n").unwrap();
        assert_eq!(rec.cols, 80);
        assert_eq!(rec.rows, 24);
        assert_eq!(rec.title, "");
    }
}