pub mod recorder;
pub mod replay;
mod search;
pub mod stream;
pub mod themes;

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, OnceLock};

pub use recorder::{RecordingFormat, RecordingStatus, SessionRecorder};
pub use replay::{parse_cast, CastEvent, CastRecording};
pub type CwdChangeCallback = Arc<dyn Fn(String) + Send + Sync>;

use alacritty_terminal::event::{Event as TermEvent, EventListener};
use alacritty_terminal::grid::{Dimensions, Scroll};
use alacritty_terminal::index::{Column, Line, Point, Side};
use alacritty_terminal::selection::{Selection, SelectionType};
use alacritty_terminal::term::cell::Flags as CellFlags;
use alacritty_terminal::term::{Config as TermConfig, Osc52, Term, TermDamage, TermMode};
use alacritty_terminal::vte::ansi::{Color, CursorShape, NamedColor, Processor};
use parking_lot::Mutex;
use regex::Regex;
use serde::{Deserialize, Serialize};

use crate::themes::{dim_argb, ContrastCache, indexed_color_to_argb, TerminalAppearance, TerminalPalette};

pub const SNAPSHOT_HEADER_BYTES: usize = 32;
pub const SNAPSHOT_CELL_BYTES: usize = 16;

pub const MODE_ALT_SCREEN: u16 = 1 << 0;
pub const MODE_BRACKETED_PASTE: u16 = 1 << 1;
pub const MODE_APP_CURSOR: u16 = 1 << 2;
pub const MODE_MOUSE_REPORT: u16 = 1 << 3;
pub const MODE_MOUSE_SGR: u16 = 1 << 4;
pub const MODE_MOUSE_UTF8: u16 = 1 << 5;
pub const MODE_MOUSE_DRAG: u16 = 1 << 6;
pub const MODE_MOUSE_MOTION: u16 = 1 << 7;
pub const MODE_ALTERNATE_SCROLL: u16 = 1 << 8;
pub const MODE_HAS_SELECTION: u16 = 1 << 9;

pub const FLAG_BOLD: u16 = 1 << 0;
pub const FLAG_ITALIC: u16 = 1 << 1;
pub const FLAG_UNDERLINE: u16 = 1 << 2;
pub const FLAG_STRIKEOUT: u16 = 1 << 3;
pub const FLAG_WIDE: u16 = 1 << 4;
pub const FLAG_WIDE_SPACER: u16 = 1 << 5;
pub const FLAG_INVERSE: u16 = 1 << 6;
pub const FLAG_DIM: u16 = 1 << 7;
pub const FLAG_SELECTED: u16 = 1 << 8;
pub const FLAG_SEARCH_MATCH: u16 = 1 << 9;
pub const FLAG_SEARCH_ACTIVE: u16 = 1 << 10;
pub const FLAG_WRAPLINE: u16 = 1 << 11;
pub const FLAG_HYPERLINK: u16 = 1 << 12;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalLinkSpan {
    pub row: i32,
    pub start_col: usize,
    pub end_col: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TerminalLinkHit {
    pub url: String,
    pub spans: Vec<TerminalLinkSpan>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CellCoord {
    /// Grid line index (0 = top visible screen line, negative = scrollback history).
    pub line: i32,
    pub col: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SelectionSpan {
    pub start: CellCoord,
    pub end: CellCoord,
}

impl SelectionSpan {
    fn ordered(self) -> (CellCoord, CellCoord) {
        if (self.start.line, self.start.col) <= (self.end.line, self.end.col) {
            (self.start, self.end)
        } else {
            (self.end, self.start)
        }
    }

    fn columns_on_line(self, line: i32, cols: usize) -> Option<(usize, usize)> {
        let (a, b) = self.ordered();
        (a.line <= line && line <= b.line).then(|| (
            if line == a.line { a.col } else { 0 },
            if line == b.line { b.col } else { cols - 1 },
        ))
    }

}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchQuery {
    pub pattern: String,
    #[serde(default)]
    pub case_sensitive: bool,
    #[serde(default)]
    pub regex: bool,
    #[serde(default)]
    pub whole_word: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SearchResult {
    pub total: usize,
    pub active_index: i32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SnapshotEncodeResult {
    Unchanged,
    Written(usize),
    BufferTooSmall { needed: usize },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct AdvanceOutcome {
    pub generation: u64,
    pub dirty: bool,
    pub sync_deadline: Option<std::time::Instant>,
}

#[derive(Debug, Clone, Copy)]
struct SearchMatch {
    line: i32,
    start_col: u16,
    end_col: u16, // inclusive
    line_signature: u64,
}

struct TermSize {
    cols: usize,
    rows: usize,
}

impl Dimensions for TermSize {
    fn total_lines(&self) -> usize {
        self.rows
    }

    fn screen_lines(&self) -> usize {
        self.rows
    }

    fn columns(&self) -> usize {
        self.cols
    }
}

pub type PtyReplyCallback = Arc<dyn Fn(String) + Send + Sync>;
pub type ClipboardStoreCallback = Arc<dyn Fn(String) + Send + Sync>;

const MAX_OSC52_BYTES: usize = 1024 * 1024;

#[derive(Clone)]
struct OrbitEventProxy {
    pty_reply: Option<PtyReplyCallback>,
    clipboard_store: Option<ClipboardStoreCallback>,
}

impl EventListener for OrbitEventProxy {
    fn send_event(&self, event: TermEvent) {
        match event {
            TermEvent::PtyWrite(reply) => {
                if let Some(cb) = &self.pty_reply {
                    cb(reply);
                }
            }
            TermEvent::ClipboardStore(_, text) => {
                if !text.is_empty() && text.len() <= MAX_OSC52_BYTES {
                    if let Some(cb) = &self.clipboard_store {
                        cb(text);
                    }
                }
            }
            _ => {}
        }
    }
}

#[derive(Default)]
struct Osc7Tracker {
    state: Osc7ScanState,
    buf: Vec<u8>,
    cwd: Option<String>,
}

#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum Osc7ScanState {
    #[default]
    Idle,
    Esc,
    OscCode0,
    OscSemi,
    Body,
    BodyEsc,
}

impl Osc7Tracker {
    fn advance(&mut self, bytes: &[u8]) {
        // Only OSC introducers can start a directory report. Preserve a trailing
        // ESC so a report split between reads is still recognized.
        let mut bytes = bytes;
        while !bytes.is_empty() {
            if self.state == Osc7ScanState::Idle && bytes.len() >= 16 {
                let Some(i) = memchr::memmem::find(bytes, b"\x1b]7;") else {
                    self.state = if bytes.ends_with(b"\x1b]7") { Osc7ScanState::OscSemi }
                        else if bytes.ends_with(b"\x1b]") { Osc7ScanState::OscCode0 }
                        else if bytes.ends_with(b"\x1b") { Osc7ScanState::Esc }
                        else { Osc7ScanState::Idle };
                    return;
                };
                self.buf.clear();
                self.state = Osc7ScanState::Body;
                bytes = &bytes[i + 4..];
                continue;
            }
            let b = bytes[0];
            bytes = &bytes[1..];
            self.state = match self.state {
                Osc7ScanState::Idle => {
                    if b == 0x1B {
                        Osc7ScanState::Esc
                    } else {
                        Osc7ScanState::Idle
                    }
                }
                Osc7ScanState::Esc => match b {
                    b']' => Osc7ScanState::OscCode0,
                    0x1B => Osc7ScanState::Esc,
                    _ => Osc7ScanState::Idle,
                },
                Osc7ScanState::OscCode0 => match b {
                    b'7' => Osc7ScanState::OscSemi,
                    0x1B => Osc7ScanState::Esc,
                    _ => Osc7ScanState::Idle,
                },
                Osc7ScanState::OscSemi => match b {
                    b';' => {
                        self.buf.clear();
                        Osc7ScanState::Body
                    }
                    0x1B => Osc7ScanState::Esc,
                    _ => Osc7ScanState::Idle,
                },
                Osc7ScanState::Body => match b {
                    0x07 => {
                        self.commit();
                        Osc7ScanState::Idle
                    }
                    0x1B => Osc7ScanState::BodyEsc,
                    _ if self.buf.len() < 2048 => {
                        self.buf.push(b);
                        Osc7ScanState::Body
                    }
                    _ => {
                        self.buf.clear();
                        Osc7ScanState::Idle
                    }
                },
                Osc7ScanState::BodyEsc => {
                    if b == b'\\' {
                        self.commit();
                        Osc7ScanState::Idle
                    } else if b == b']' {
                        self.buf.clear();
                        Osc7ScanState::OscCode0
                    } else {
                        self.buf.clear();
                        Osc7ScanState::Idle
                    }
                }
            };
        }
    }

    fn commit(&mut self) {
        let raw = String::from_utf8_lossy(&self.buf);
        let trimmed = raw.trim();
        let path_part = if let Some(rest) = trimmed.strip_prefix("file://") {
            match rest.find('/') {
                Some(idx) => &rest[idx..],
                None => "",
            }
        } else if trimmed.starts_with('/') || trimmed.starts_with('~') {
            trimmed
        } else {
            ""
        };
        if !path_part.is_empty() {
            let decoded = percent_decode_utf8(path_part);
            if (decoded.starts_with('/') || decoded.starts_with('~')) && !decoded.contains('\0') {
                self.cwd = Some(decoded);
            }
        }
        self.buf.clear();
    }
}

fn percent_decode_utf8(input: &str) -> String {
    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex_val(bytes[i + 1]), hex_val(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8(out).unwrap_or_else(|_| input.to_string())
}

fn hex_val(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}

fn parse_prompt_cwd_from_line(line: &str) -> Option<String> {
    let trimmed = line.trim();
    if trimmed.is_empty() {
        return None;
    }
    // Strip trailing shell prompt markers like `$`, `#`, `%`, `❯`, `➜`, `>`
    let without_marker = trimmed
        .trim_end_matches(|c: char| matches!(c, '$' | '#' | '%' | '>' | '❯' | '➜' | ' '))
        .trim_end_matches([']', ')'])
        .trim();
    if without_marker.is_empty() {
        return None;
    }
    // Case 1: `user@host:/var/www/app` or `root@prod:~/deploy`
    if let Some(colon_idx) = without_marker.rfind(':') {
        let candidate = without_marker[colon_idx + 1..].trim();
        if is_plausible_posix_cwd(candidate) {
            return Some(candidate.to_string());
        }
    }
    // Case 2: `[user@host /etc/nginx]` or `~/project`
    if let Some(last_tok) = without_marker.split_whitespace().last() {
        if is_plausible_posix_cwd(last_tok) {
            return Some(last_tok.to_string());
        }
    }
    None
}

fn is_plausible_posix_cwd(s: &str) -> bool {
    if !(s == "~" || s.starts_with("~/") || s.starts_with('/')) {
        return false;
    }
    !s.chars()
        .any(|c| c.is_control() || matches!(c, ' ' | '\t' | '"' | '\'' | ';' | '|' | '&'))
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SelectionKind {
    Simple,
    Word,
    Line,
}

struct InnerState {
    term: Term<OrbitEventProxy>,
    processor: Processor,
    osc7: Osc7Tracker,
    palette: TerminalPalette,
    min_contrast: f32,
    selection: Option<SelectionSpan>,
    selection_anchor: Option<(CellCoord, CellCoord)>,
    selection_kind: SelectionKind,
    history: Option<Arc<search::SearchImage>>,
    content_revision: u64,
    layout_revision: u64,
    search_rows: Option<search::RowOrigins>,
    damage_base: u64,
    damaged_rows: Vec<usize>,
    displayed_selection: Option<SelectionSpan>,
    search_damage: Vec<bool>,
    search_request: u64,
    cached_query: Option<SearchQuery>,
    search_matches: Vec<SearchMatch>,
    active_search: Option<usize>,
}

impl InnerState {
    fn clamp_coord(&self, coord: CellCoord) -> CellCoord {
        let top = self.term.topmost_line().0;
        let bottom = self.term.bottommost_line().0;
        let last_col = self.term.columns().saturating_sub(1);
        CellCoord {
            line: coord.line.clamp(top, bottom),
            col: coord.col.min(last_col),
        }
    }

    fn snap_ordered_span(&self, raw_a: CellCoord, raw_b: CellCoord) -> SelectionSpan {
        let cols = self.term.columns();
        let a0 = self.clamp_coord(raw_a);
        let b0 = self.clamp_coord(raw_b);
        let (mut a, mut b) = if (a0.line, a0.col) <= (b0.line, b0.col) {
            (a0, b0)
        } else {
            (b0, a0)
        };
        if cols > 0 {
            let grid = self.term.grid();
            let start_flags = grid[Line(a.line)][Column(a.col)].flags;
            if start_flags.contains(CellFlags::WIDE_CHAR_SPACER) && a.col > 0 {
                a.col -= 1;
            }
            let end_flags = grid[Line(b.line)][Column(b.col)].flags;
            if end_flags.contains(CellFlags::WIDE_CHAR) && b.col + 1 < cols {
                b.col += 1;
            }
        }
        SelectionSpan { start: a, end: b }
    }

    fn set_selection_state(
        &mut self,
        span: Option<SelectionSpan>,
        anchor: Option<(CellCoord, CellCoord)>,
        kind: SelectionKind,
    ) {
        self.selection = span;
        self.selection_anchor = anchor;
        self.selection_kind = kind;
        self.term.selection = span.map(|s| {
            let (a, b) = s.ordered();
            let mut sel = Selection::new(
                SelectionType::Simple,
                Point::new(Line(a.line), Column(a.col)),
                Side::Left,
            );
            sel.update(Point::new(Line(b.line), Column(b.col)), Side::Right);
            sel
        });
    }

    fn clear_selection_state(&mut self) -> bool {
        let had = self.selection.take().is_some();
        self.selection_anchor = None;
        self.selection_kind = SelectionKind::Simple;
        self.term.selection = None;
        had
    }

    fn sync_selection_after_advance(&mut self, prev_span: Option<SelectionSpan>) {
        let Some(prev) = prev_span else {
            return;
        };
        let next = self
            .term
            .selection
            .as_ref()
            .and_then(|s| s.to_range(&self.term))
            .map(|r| SelectionSpan {
                start: CellCoord {
                    line: r.start.line.0,
                    col: r.start.column.0,
                },
                end: CellCoord {
                    line: r.end.line.0,
                    col: r.end.column.0,
                },
            });
        let Some(next_span) = next else {
            self.selection = None;
            self.selection_anchor = None;
            self.selection_kind = SelectionKind::Simple;
            self.term.selection = None;
            return;
        };
        let (prev_a, prev_b) = prev.ordered();
        let top = self.term.topmost_line().0;
        let delta = if next_span.start.line == top && next_span.end.line > top {
            next_span.end.line - prev_b.line
        } else {
            next_span.start.line - prev_a.line
        };
        self.selection = Some(next_span);
        if delta != 0 {
            if let Some((a, b)) = self.selection_anchor {
                let shifted_a = self.clamp_coord(CellCoord {
                    line: a.line.saturating_add(delta),
                    col: a.col,
                });
                let shifted_b = self.clamp_coord(CellCoord {
                    line: b.line.saturating_add(delta),
                    col: b.col,
                });
                self.selection_anchor = Some((shifted_a, shifted_b));
            }
        }
    }
}

/// Thread-safe headless terminal state machine decoupled from Flutter UI.
/// Always processes SSH output in Rust regardless of window visibility so
/// background sessions never stall or flood the screen upon restore.
pub struct HeadlessTerminal {
    inner: Mutex<InnerState>,
    recorder: Mutex<Option<SessionRecorder>>,
    cwd_change: Mutex<Option<CwdChangeCallback>>,
    search_worker: Mutex<()>,
    generation: AtomicU64,
    visible: AtomicBool,
    snapshot_waiting: AtomicBool,
}

impl HeadlessTerminal {
    pub fn new(
        cols: u16,
        rows: u16,
        appearance: TerminalAppearance,
        pty_reply: Option<PtyReplyCallback>,
    ) -> Self {
        Self::new_with_callbacks(cols, rows, appearance, pty_reply, None)
    }

    pub fn new_with_callbacks(
        cols: u16,
        rows: u16,
        appearance: TerminalAppearance,
        pty_reply: Option<PtyReplyCallback>,
        clipboard_store: Option<ClipboardStoreCallback>,
    ) -> Self {
        let size = TermSize {
            cols: usize::from(cols.max(2)),
            rows: usize::from(rows.max(1)),
        };
        let mut config = TermConfig::default();
        config.scrolling_history = 10_000;
        config.osc52 = Osc52::OnlyCopy;
        let term = Term::new(
            config,
            &size,
            OrbitEventProxy {
                pty_reply,
                clipboard_store,
            },
        );
        Self {
            inner: Mutex::new(InnerState {
                term,
                processor: Processor::new(),
                osc7: Osc7Tracker::default(),
                palette: appearance.palette,
                min_contrast: appearance.minimum_contrast,
                selection: None,
                selection_anchor: None,
                selection_kind: SelectionKind::Simple,
                history: None,
                content_revision: 0,
                layout_revision: 0,
                search_rows: None,
                damage_base: 0,
                damaged_rows: Vec::new(),
                displayed_selection: None,
                search_damage: Vec::new(),
                search_request: 0,
                cached_query: None,
                search_matches: Vec::new(),
                active_search: None,
            }),
            recorder: Mutex::new(None),
            cwd_change: Mutex::new(None),
            search_worker: Mutex::new(()),
            generation: AtomicU64::new(1),
            visible: AtomicBool::new(true),
            snapshot_waiting: AtomicBool::new(false),
        }
    }

    pub fn generation(&self) -> u64 {
        self.generation.load(Ordering::Acquire)
    }

    pub fn is_visible(&self) -> bool {
        self.visible.load(Ordering::Acquire)
    }

    pub fn is_alternate_screen(&self) -> bool {
        self.inner.lock().term.mode().contains(TermMode::ALT_SCREEN)
    }

    pub fn set_cwd_callback(&self, cb: Option<CwdChangeCallback>) {
        *self.cwd_change.lock() = cb;
    }

    pub fn start_recording(
        &self,
        path: PathBuf,
        format: RecordingFormat,
        title: &str,
    ) -> Result<RecordingStatus, String> {
        let (cols, rows) = {
            let state = self.inner.lock();
            (state.term.columns() as u16, state.term.screen_lines() as u16)
        };
        let rec = SessionRecorder::start(path, format, cols, rows, title)?;
        let status = rec.status(true);
        *self.recorder.lock() = Some(rec);
        Ok(status)
    }

    pub fn stop_recording(&self) -> Option<RecordingStatus> {
        let mut rec = self.recorder.lock().take()?;
        rec.flush();
        Some(rec.status(false))
    }

    pub fn recording_status(&self) -> Option<RecordingStatus> {
        self.recorder.lock().as_ref().map(|r| r.status(true))
    }

    pub fn set_visible(&self, visible: bool) -> u64 {
        self.visible.store(visible, Ordering::Release);
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn set_appearance(&self, appearance: TerminalAppearance) -> Option<u64> {
        let mut state = self.inner.lock();
        if state.palette == appearance.palette && state.min_contrast == appearance.minimum_contrast {
            return None;
        }
        state.palette = appearance.palette;
        state.damage_base = 0;
        state.min_contrast = appearance.minimum_contrast;
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    /// Feeds raw PTY/SSH bytes into the headless VT state machine.
    /// Returns the new generation number.
    pub fn advance(&self, bytes: &[u8]) -> u64 {
        self.advance_stream(bytes).generation
    }

    /// Feeds raw PTY/SSH bytes in bounded slices so UI snapshot reads never starve,
    /// while honoring DEC `?2026` synchronized updates (`\x1b[?2026h ... \x1b[?2026l`).
    pub fn advance_stream(&self, bytes: &[u8]) -> AdvanceOutcome {
        if bytes.is_empty() {
            return AdvanceOutcome {
                generation: self.generation(),
                dirty: false,
                sync_deadline: None,
            };
        }
        if let Some(rec) = self.recorder.lock().as_mut() {
            rec.write_output(bytes);
        }
        const SLICE_BYTES: usize = 16 * 1024;
        const BSU_ESCAPE: &[u8] = b"\x1b[?2026h";

        let mut any_dirty = false;
        let mut sync_deadline = None;
        let mut changed_cwd: Option<String> = None;

        for (idx, chunk) in bytes.chunks(SLICE_BYTES).enumerate() {
            if idx > 0 && self.snapshot_waiting.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
            let mut state = self.inner.lock();
            let was_syncing = state.processor.sync_timeout().sync_timeout().is_some();
            let synced_before = state.processor.sync_bytes_count();
            let alternate = state.term.mode().contains(TermMode::ALT_SCREEN);
            let prev_osc7 = state.osc7.cwd.clone();
            let prev_selection = state.selection;

            let InnerState {
                ref mut term,
                ref mut processor,
                ref mut osc7,
                ..
            } = *state;
            osc7.advance(chunk);
            if osc7.cwd != prev_osc7 {
                if let Some(next_cwd) = &osc7.cwd {
                    changed_cwd = Some(next_cwd.clone());
                }
            }
            processor.advance(term, chunk);

            let deadline = processor.sync_timeout().sync_timeout();
            let synced_after = processor.sync_bytes_count();
            let absorbed_in_sync = deadline.is_some()
                && ((was_syncing && synced_after == synced_before + chunk.len())
                    || (!was_syncing
                        && chunk.starts_with(BSU_ESCAPE)
                        && synced_after + BSU_ESCAPE.len() == chunk.len()));

            if !absorbed_in_sync {
                if alternate != state.term.mode().contains(TermMode::ALT_SCREEN) {
                    state.invalidate_search();
                }
                state.sync_selection_after_advance(prev_selection);
                state.content_revision = state.content_revision.wrapping_add(1);
                state.cached_query = None;
                state.history = None;
                any_dirty = true;
            }
            sync_deadline = deadline;
        }

        if let Some(cwd) = changed_cwd {
            if let Some(cb) = self.cwd_change.lock().clone() {
                (cb)(cwd);
            }
        }

        let generation = if any_dirty {
            self.generation.fetch_add(1, Ordering::AcqRel) + 1
        } else {
            self.generation()
        };
        AdvanceOutcome {
            generation,
            dirty: any_dirty,
            sync_deadline,
        }
    }

    /// Flushes any active DEC `?2026` synchronized update buffer if its timeout has elapsed.
    pub fn flush_expired_sync(&self) -> Option<u64> {
        self.flush_sync(false)
    }

    /// No more ESU bytes or timer ticks will arrive after EOF.
    pub fn finish_stream(&self) -> u64 {
        self.flush_sync(true).unwrap_or_else(|| self.generation())
    }

    fn flush_sync(&self, force: bool) -> Option<u64> {
        let mut state = self.inner.lock();
        let deadline = state.processor.sync_timeout().sync_timeout()?;
        if !force && std::time::Instant::now() < deadline {
            return None;
        }
        let alternate = state.term.mode().contains(TermMode::ALT_SCREEN);
        let prev_selection = state.selection;
        let InnerState {
            ref mut term,
            ref mut processor,
            ..
        } = *state;
        processor.stop_sync(term);
        if alternate != state.term.mode().contains(TermMode::ALT_SCREEN) {
            state.invalidate_search();
        }
        state.sync_selection_after_advance(prev_selection);
        state.content_revision = state.content_revision.wrapping_add(1);
        state.cached_query = None;
        state.history = None;
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    pub fn resize(&self, cols: u16, rows: u16) -> u64 {
        self.resize_if_changed(cols, rows)
            .unwrap_or_else(|| self.generation())
    }

    pub fn resize_if_changed(&self, cols: u16, rows: u16) -> Option<u64> {
        let size = TermSize {
            cols: usize::from(cols.max(2)),
            rows: usize::from(rows.max(1)),
        };
        let mut state = self.inner.lock();
        if state.term.columns() == size.cols && state.term.screen_lines() == size.rows {
            return None;
        }
        state.term.resize(size);
        state.invalidate_search();
        state.clear_selection_state();
        state.damage_base = 0;
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    pub fn scroll(&self, delta_lines: i32) -> Option<u64> {
        let mut state = self.inner.lock();
        let previous = state.term.grid().display_offset();
        state.term.scroll_display(Scroll::Delta(delta_lines));
        if state.term.grid().display_offset() == previous {
            return None;
        }
        state.damage_base = 0;
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    pub fn scroll_to_bottom(&self) -> u64 {
        let mut state = self.inner.lock();
        state.term.scroll_display(Scroll::Bottom);
        state.damage_base = 0;
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn prepare_for_input(&self, clear_selection: bool, scroll_to_bottom: bool) -> Option<u64> {
        let mut state = self.inner.lock();
        let mut changed = false;
        if clear_selection && state.clear_selection_state() {
            changed = true;
        }
        if scroll_to_bottom && state.term.grid().display_offset() > 0 {
            state.term.scroll_display(Scroll::Bottom);
            changed = true;
        }
        if !changed {
            return None;
        }
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    pub fn clear(&self) -> u64 {
        let mut state = self.inner.lock();
        let InnerState {
            ref mut term,
            ref mut processor,
            ..
        } = *state;
        // ED 2 can move the visible screen into history. Erase history afterwards and
        // restore DECTCEM cursor visibility in case an interrupted TUI left it hidden.
        processor.stop_sync(term);
        processor.advance(term, b"\x1b[2J\x1b[3J\x1b[H\x1b[?25h");
        state.clear_selection_state();
        state.damage_base = 0;
        state.invalidate_search();
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// Soft-resets terminal modes that interrupted TUI apps can leave wedged
    /// (hidden cursor, alt screen, mouse reporting, bracketed paste, scrollback offset).
    pub fn reset_terminal(&self) -> u64 {
        let mut state = self.inner.lock();
        let InnerState {
            ref mut term,
            ref mut processor,
            ..
        } = *state;
        processor.stop_sync(term);
        processor.advance(
            term,
            b"\x1b[!p\x1b[?1049l\x1b[?1000l\x1b[?1002l\x1b[?1003l\x1b[?1005l\x1b[?1006l\x1b[?2004l\x1b[?25h\x1b[0 q",
        );
        term.scroll_display(Scroll::Bottom);
        state.clear_selection_state();
        state.damage_base = 0;
        state.invalidate_search();
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn set_viewport_selection(
        &self,
        start_row: i32,
        start_col: usize,
        end_row: i32,
        end_col: usize,
    ) -> u64 {
        let mut state = self.inner.lock();
        let offset = state.term.grid().display_offset() as i32;
        let raw_start = CellCoord {
            line: start_row - offset,
            col: start_col,
        };
        let raw_end = CellCoord {
            line: end_row - offset,
            col: end_col,
        };
        let selection = state.snap_ordered_span(raw_start, raw_end);
        let anchor_span = state.snap_ordered_span(raw_start, raw_start);
        let anchor = (anchor_span.start, anchor_span.end);
        if state.selection == Some(selection)
            && state.selection_anchor == Some(anchor)
            && state.selection_kind == SelectionKind::Simple
        {
            return self.generation();
        }
        state.set_selection_state(Some(selection), Some(anchor), SelectionKind::Simple);
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// Extends the active selection from its stored grid-space anchor to `(viewport_row, col)`.
    /// Preserves the anchor across scrollback changes and live output scrolling, and honors
    /// word/line selection granularity when extending a double-click or triple-click selection.
    /// Returns `(has_selection, Some(new_generation))` when the selection changed.
    pub fn extend_viewport_selection(&self, viewport_row: i32, col: usize) -> (bool, Option<u64>) {
        let mut state = self.inner.lock();
        let cols = state.term.columns();
        if cols == 0 {
            return (false, None);
        }
        let anchor = match state.selection_anchor {
            Some(a) => a,
            None => match state.selection {
                Some(s) => {
                    let (a, _) = s.ordered();
                    (a, a)
                }
                None => return (false, None),
            },
        };
        let offset = state.term.grid().display_offset() as i32;
        let target = state.clamp_coord(CellCoord {
            line: viewport_row - offset,
            col,
        });
        let kind = state.selection_kind;
        let next = match kind {
            SelectionKind::Simple => {
                let (anchor_start, anchor_end) = anchor;
                if (target.line, target.col) < (anchor_start.line, anchor_start.col) {
                    state.snap_ordered_span(target, anchor_end)
                } else if (target.line, target.col) > (anchor_end.line, anchor_end.col) {
                    state.snap_ordered_span(anchor_start, target)
                } else {
                    state.snap_ordered_span(anchor_start, anchor_end)
                }
            }
            SelectionKind::Word => {
                let (t_start, t_end) = word_span_at_locked(&state, target.line, target.col)
                    .unwrap_or_else(|| {
                        let single = state.snap_ordered_span(target, target);
                        (single.start, single.end)
                    });
                let min_coord = if (anchor.0.line, anchor.0.col) <= (t_start.line, t_start.col) {
                    anchor.0
                } else {
                    t_start
                };
                let max_coord = if (anchor.1.line, anchor.1.col) >= (t_end.line, t_end.col) {
                    anchor.1
                } else {
                    t_end
                };
                state.snap_ordered_span(min_coord, max_coord)
            }
            SelectionKind::Line => {
                let (first_line, last_line) = logical_line_range(&state, target.line);
                let l_start = CellCoord {
                    line: first_line,
                    col: 0,
                };
                let l_end = CellCoord {
                    line: last_line,
                    col: cols.saturating_sub(1),
                };
                let min_coord = if (anchor.0.line, anchor.0.col) <= (l_start.line, l_start.col) {
                    anchor.0
                } else {
                    l_start
                };
                let max_coord = if (anchor.1.line, anchor.1.col) >= (l_end.line, l_end.col) {
                    anchor.1
                } else {
                    l_end
                };
                SelectionSpan {
                    start: min_coord,
                    end: max_coord,
                }
            }
        };
        if state.selection == Some(next) {
            return (true, None);
        }
        state.set_selection_state(Some(next), Some(anchor), kind);
        (true, Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1))
    }

    pub fn clear_selection(&self) -> Option<u64> {
        let mut state = self.inner.lock();
        if !state.clear_selection_state() {
            return None;
        }
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    /// Returns the most recently reported shell working directory via OSC 7,
    /// falling back to parsing standard POSIX shell prompt paths on the cursor line.
    pub fn current_working_dir(&self) -> Option<String> {
        let state = self.inner.lock();
        if let Some(cwd) = &state.osc7.cwd {
            return Some(cwd.clone());
        }
        if state.term.mode().contains(TermMode::ALT_SCREEN) {
            return None;
        }
        let grid = state.term.grid();
        let cursor_line = grid.cursor.point.line;
        let max_col = grid.cursor.point.column.0.min(state.term.columns());
        let row = &grid[cursor_line];
        let mut line_str = String::with_capacity(max_col);
        for col in 0..max_col {
            let cell = &row[Column(col)];
            if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER)
                || cell.flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }
            line_str.push(cell.c);
        }
        parse_prompt_cwd_from_line(&line_str)
    }

    pub fn select_all(&self) -> u64 {
        let mut state = self.inner.lock();
        let top = state.term.topmost_line().0;
        let bottom = state.term.bottommost_line().0;
        let last_col = state.term.columns().saturating_sub(1);
        let start = CellCoord { line: top, col: 0 };
        let end = CellCoord {
            line: bottom,
            col: last_col,
        };
        state.set_selection_state(
            Some(SelectionSpan { start, end }),
            Some((start, start)),
            SelectionKind::Simple,
        );
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// Selects the semantic word (or full detected link) at the given viewport cell.
    /// Returns `None` when the clicked cell is blank whitespace so empty bars are never selected.
    pub fn select_word_at(&self, viewport_row: i32, col: usize) -> Option<u64> {
        let mut state = self.inner.lock();
        let cols = state.term.columns();
        if cols == 0 {
            return None;
        }
        let offset = state.term.grid().display_offset() as i32;
        let top = state.term.topmost_line().0;
        let bottom = state.term.bottommost_line().0;
        let line_idx = (viewport_row - offset).clamp(top, bottom);
        let col = col.min(cols - 1);

        let Some((raw_start, raw_end)) = word_span_at_locked(&state, line_idx, col) else {
            if state.clear_selection_state() {
                self.generation.fetch_add(1, Ordering::AcqRel);
            }
            return None;
        };
        let span = state.snap_ordered_span(raw_start, raw_end);
        state.set_selection_state(
            Some(span),
            Some((span.start, span.end)),
            SelectionKind::Word,
        );
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    /// Selects the entire logical (soft-wrapped) line containing [viewport_row].
    pub fn select_line_at(&self, viewport_row: i32) -> u64 {
        let mut state = self.inner.lock();
        let cols = state.term.columns();
        let offset = state.term.grid().display_offset() as i32;
        let top = state.term.topmost_line().0;
        let bottom = state.term.bottommost_line().0;
        let line_idx = (viewport_row - offset).clamp(top, bottom);
        let (first_line, last_line) = logical_line_range(&state, line_idx);
        let last_col = cols.saturating_sub(1);
        let start = CellCoord {
            line: first_line,
            col: 0,
        };
        let end = CellCoord {
            line: last_line,
            col: last_col,
        };
        state.set_selection_state(
            Some(SelectionSpan { start, end }),
            Some((start, end)),
            SelectionKind::Line,
        );
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    /// Resolves an OSC 8 hyperlink or sniffed plain-text URL covering `(viewport_row, col)`.
    pub fn link_at(&self, viewport_row: i32, col: usize) -> Option<TerminalLinkHit> {
        let state = self.inner.lock();
        let cols = state.term.columns();
        let rows = state.term.screen_lines() as i32;
        if cols == 0 || rows == 0 {
            return None;
        }
        let offset = state.term.grid().display_offset() as i32;
        let top = state.term.topmost_line().0;
        let bottom = state.term.bottommost_line().0;
        let line_idx = (viewport_row - offset).clamp(top, bottom);
        let mut col = col.min(cols - 1);
        {
            let grid = state.term.grid();
            let cell = &grid[Line(line_idx)][Column(col)];
            if (cell.flags.contains(CellFlags::WIDE_CHAR_SPACER)
                || cell.flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER))
                && col > 0
            {
                col -= 1;
            }
        }
        let (url, start, end) = find_link_coords_locked(&state, line_idx, col)?;
        let mut spans = Vec::new();
        for l in start.line..=end.line {
            let vrow = l + offset;
            if vrow < 0 || vrow >= rows {
                continue;
            }
            let sc = if l == start.line { start.col } else { 0 };
            let ec = if l == end.line {
                end.col.min(cols - 1)
            } else {
                cols - 1
            };
            if sc <= ec {
                spans.push(TerminalLinkSpan {
                    row: vrow,
                    start_col: sc,
                    end_col: ec,
                });
            }
        }
        if spans.is_empty() {
            return None;
        }
        Some(TerminalLinkHit { url, spans })
    }

    pub fn extract_selection_text(&self) -> String {
        let mut state = self.inner.lock();
        let Some(span) = state.selection else { return String::new(); };
        let (start, end) = span.ordered();
        let cols = state.term.columns();
        let top = start.line.max(state.term.topmost_line().0);
        let bottom = end.line.min(state.term.bottommost_line().0);
        let revision = state.content_revision;
        if top > bottom { return String::new(); }
        if start.col == 0 && end.col + 1 == cols && bottom - top >= 64 {
            if let Some(image) = state.history.as_ref().filter(|h| h.revision == revision).cloned() {
                drop(state);
                if let Some(text) = image.copy_lines(top, bottom) { return text; }
                state = self.inner.lock();
            }
        }
        let mut out = String::with_capacity(((bottom - top + 1) as usize * cols).min(4 * 1024 * 1024));
        let mut line = top;
        loop {
            if state.content_revision != revision {
                // Never splice together text from two different terminal images.
                out.clear();
                if let Some(current) = state.selection {
                    let (a, b) = current.ordered();
                    Self::copy_rows(&state, a, b, a.line.max(state.term.topmost_line().0),
                        b.line.min(state.term.bottommost_line().0), &mut out);
                }
                return out;
            }
            let last = (line + 63).min(bottom);
            Self::copy_rows(&state, start, end, line, last, &mut out);
            if last == bottom { return out; }
            drop(state);
            line = last + 1;
            state = self.inner.lock();
        }
    }

    fn copy_rows(state: &InnerState, start: CellCoord, end: CellCoord, first: i32, last: i32, out: &mut String) {
        let grid = state.term.grid();
        let cols = state.term.columns();
        let bottom = end.line.min(state.term.bottommost_line().0);
        for line in first..=last {
            let row = &grid[Line(line)];
            let from = if line == start.line { start.col } else { 0 };
            let to = if line == end.line { end.col.min(cols - 1) } else { cols - 1 };
            let base = out.len();
            for col in from..=to {
                let cell = &row[Column(col)];
                if cell.flags.intersects(CellFlags::WIDE_CHAR_SPACER | CellFlags::LEADING_WIDE_CHAR_SPACER) {
                    continue;
                }
                out.push(cell.c);
                if let Some(zw) = cell.zerowidth() { out.extend(zw.iter().copied()); }
            }
            if line == bottom || !row[Column(cols - 1)].flags.contains(CellFlags::WRAPLINE) {
                out.truncate(base + out[base..].trim_end().len());
                if line < bottom { out.push('\n'); }
            }
        }
    }

    pub fn snapshot_byte_len(&self) -> usize {
        let state = self.inner.lock();
        SNAPSHOT_HEADER_BYTES + state.term.columns() * state.term.screen_lines() * SNAPSHOT_CELL_BYTES
    }

    /// Encodes the current visible viewport directly into caller-provided `out`
    /// without allocating an intermediate `Vec<u8>`.
    pub fn encode_viewport_snapshot_into(
        &self,
        last_generation: u64,
        out: &mut [u8],
    ) -> SnapshotEncodeResult {
        if self.generation() == last_generation {
            return SnapshotEncodeResult::Unchanged;
        }
        self.encode_locked(&self.inner.lock(), last_generation, out)
    }

    /// None means the writer owns the grid. The display should retry at its next vsync.
    pub fn try_encode_viewport_snapshot_into(
        &self,
        last_generation: u64,
        out: &mut [u8],
    ) -> Option<SnapshotEncodeResult> {
        if self.generation() == last_generation {
            return Some(SnapshotEncodeResult::Unchanged);
        }
        let state = self.try_display_lock()?;
        Some(self.encode_locked(&state, last_generation, out))
    }

    fn try_display_lock(&self) -> Option<parking_lot::MutexGuard<'_, InnerState>> {
        if let Some(state) = self.inner.try_lock() {
            return Some(state);
        }
        self.snapshot_waiting.store(true, Ordering::Release);
        let guard = self.inner.try_lock_for(std::time::Duration::from_micros(150));
        self.snapshot_waiting.store(false, Ordering::Release);
        guard
    }

    /// Writes a complete, directly readable snapshot into the inactive display slot.
    /// A bit per changed row precedes the legacy 12-byte base/range trailer.
    /// Only the last two sets of modified rows need writing when alternating slots.
    pub fn try_update_viewport(
        &self,
        last_generation: u64,
        previous: &[u8],
        out: &mut [u8],
    ) -> Option<SnapshotEncodeResult> {
        if self.generation() == last_generation {
            return Some(SnapshotEncodeResult::Unchanged);
        }
        let mut state = self.try_display_lock()?;
        let generation = self.generation();
        if generation == last_generation {
            return Some(SnapshotEncodeResult::Unchanged);
        }
        let rows = state.term.screen_lines();
        let stride = state.term.columns() * SNAPSHOT_CELL_BYTES;
        let cells_end = SNAPSHOT_HEADER_BYTES + rows * stride;
        let trailer = cells_end + rows.div_ceil(8);
        let needed = trailer + 12;
        if out.len() < needed {
            return Some(SnapshotEncodeResult::BufferTooSmall { needed });
        }

        let mut dirty = std::mem::take(&mut state.damaged_rows);
        dirty.clear();
        let can_patch = last_generation != 0
            && state.damage_base == last_generation
            && previous.len() == needed
            && previous[..8] == last_generation.to_le_bytes()
            && previous[8..10] == (state.term.columns() as u16).to_le_bytes()
            && previous[10..12] == (rows as u16).to_le_bytes()
            && previous[12..16] == (state.term.grid().display_offset() as u32).to_le_bytes();
        let partial = match state.term.damage() {
            TermDamage::Partial(lines) if can_patch => {
                let mut damaged_cells = 0;
                for line in lines {
                    dirty.push(line.line);
                    damaged_cells += line.right - line.left + 1;
                }
                damaged_cells <= rows * state.term.columns() / 2
            }
            _ => false,
        };
        let mut first = rows;
        let mut end = 0;
        out[cells_end..trailer].fill(0);
        if partial {
            // Alacritty reports viewport-relative damage, including scrollback.
            // Our selection and search overlays are independent of its grid.
            if state.displayed_selection != state.selection {
                let cols = state.term.columns();
                let offset = state.term.grid().display_offset() as i32;
                for row in 0..rows {
                    let line = row as i32 - offset;
                    let before = state.displayed_selection.and_then(|s| s.columns_on_line(line, cols));
                    let after = state.selection.and_then(|s| s.columns_on_line(line, cols));
                    if before != after { dirty.push(row); }
                }
            }
            dirty.extend(state.search_damage.iter().take(rows).enumerate().filter_map(|(i, &hit)| hit.then_some(i)));
            if dirty.len() > 1 {
                dirty.sort_unstable();
                dirty.dedup();
            }
            // Bring this inactive slot up to the previous generation before applying damage.
            if previous[trailer..trailer + 8] == out[..8] && out[..8] != [0; 8] {
                for row in 0..rows {
                    if previous[cells_end + row / 8] & (1 << (row % 8)) != 0 {
                        let start = SNAPSHOT_HEADER_BYTES + row * stride;
                        out[start..start + stride].copy_from_slice(&previous[start..start + stride]);
                    }
                }
            } else {
                out[SNAPSHOT_HEADER_BYTES..cells_end].copy_from_slice(&previous[SNAPSHOT_HEADER_BYTES..cells_end]);
            }
            let mut runs = dirty.iter().copied().peekable();
            while let Some(start) = runs.next() {
                let mut stop = start + 1;
                while runs.next_if_eq(&stop).is_some() { stop += 1; }
                Self::encode_rows(&state, start..stop, out);
            }
        } else {
            Self::encode_rows(&state, 0..rows, out);
            dirty.clear();
            if can_patch {
                // A multiplexer may redraw every pane to change just its status line.
                dirty.extend(0..rows);
            }
        }
        if can_patch {
            for &row in &dirty {
                let start = SNAPSHOT_HEADER_BYTES + row * stride;
                if out[start..start + stride] != previous[start..start + stride] {
                    out[cells_end + row / 8] |= 1 << (row % 8);
                    first = first.min(row);
                    end = row + 1;
                }
            }
            if end == 0 {
                first = 0;
            }
        } else {
            first = 0;
            end = rows;
        }
        Self::encode_header(&state, generation, out);
        let base = if can_patch { last_generation } else { 0 };
        out[trailer..trailer + 8].copy_from_slice(&base.to_le_bytes());
        out[trailer + 8..trailer + 10].copy_from_slice(&(first as u16).to_le_bytes());
        out[trailer + 10..needed].copy_from_slice(&(end as u16).to_le_bytes());
        state.displayed_selection = state.selection;
        state.search_damage.clear();
        state.damaged_rows = dirty;
        state.damage_base = generation;
        state.term.reset_damage();
        Some(SnapshotEncodeResult::Written(needed))
    }

    fn encode_locked(
        &self,
        state: &InnerState,
        last_generation: u64,
        out: &mut [u8],
    ) -> SnapshotEncodeResult {
        let current_gen = self.generation();
        if current_gen == last_generation {
            return SnapshotEncodeResult::Unchanged;
        }
        let cols = state.term.columns();
        let rows = state.term.screen_lines();
        let cell_count = cols * rows;
        let needed = SNAPSHOT_HEADER_BYTES + cell_count * SNAPSHOT_CELL_BYTES;
        if out.len() < needed {
            return SnapshotEncodeResult::BufferTooSmall { needed };
        }

        Self::encode_header(state, current_gen, out);
        Self::encode_rows(state, 0..rows, out);
        SnapshotEncodeResult::Written(needed)
    }

    fn encode_header(state: &InnerState, current_gen: u64, out: &mut [u8]) {
        let cols = state.term.columns();
        let rows = state.term.screen_lines();
        let cell_count = cols * rows;
        let grid = state.term.grid();
        let display_offset = grid.display_offset();
        let total_lines = grid.total_lines();
        let mode = *state.term.mode();
        let cursor = state.term.renderable_content().cursor;
        let cursor_viewport_row = cursor.point.line.0 + display_offset as i32;
        let cursor_visible =
            mode.contains(TermMode::SHOW_CURSOR) && cursor_viewport_row >= 0 && cursor_viewport_row < rows as i32;

        let cursor_shape: u8 = match cursor.shape {
            CursorShape::Block => 0,
            CursorShape::Underline => 1,
            CursorShape::Beam => 2,
            CursorShape::HollowBlock => 3,
            CursorShape::Hidden => 4,
        };

        let mut mode_flags: u16 = 0;
        if mode.contains(TermMode::ALT_SCREEN) {
            mode_flags |= MODE_ALT_SCREEN;
        }
        if mode.contains(TermMode::BRACKETED_PASTE) {
            mode_flags |= MODE_BRACKETED_PASTE;
        }
        if mode.contains(TermMode::APP_CURSOR) {
            mode_flags |= MODE_APP_CURSOR;
        }
        if mode.intersects(TermMode::MOUSE_MODE) {
            mode_flags |= MODE_MOUSE_REPORT;
        }
        if mode.contains(TermMode::SGR_MOUSE) {
            mode_flags |= MODE_MOUSE_SGR;
        }
        if mode.contains(TermMode::UTF8_MOUSE) {
            mode_flags |= MODE_MOUSE_UTF8;
        }
        if mode.contains(TermMode::MOUSE_DRAG) {
            mode_flags |= MODE_MOUSE_DRAG;
        }
        if mode.contains(TermMode::MOUSE_MOTION) {
            mode_flags |= MODE_MOUSE_MOTION;
        }
        if mode.contains(TermMode::ALTERNATE_SCROLL) {
            mode_flags |= MODE_ALTERNATE_SCROLL;
        }
        if state.selection.is_some() {
            mode_flags |= MODE_HAS_SELECTION;
        }

        out[0..8].copy_from_slice(&current_gen.to_le_bytes());
        out[8..10].copy_from_slice(&(cols as u16).to_le_bytes());
        out[10..12].copy_from_slice(&(rows as u16).to_le_bytes());
        out[12..16].copy_from_slice(&(display_offset as u32).to_le_bytes());
        out[16..20].copy_from_slice(&(total_lines as u32).to_le_bytes());
        out[20..22].copy_from_slice(&(cursor_viewport_row as i16).to_le_bytes());
        out[22..24].copy_from_slice(&(cursor.point.column.0 as i16).to_le_bytes());
        out[24] = cursor_shape;
        out[25] = u8::from(cursor_visible);
        out[26..28].copy_from_slice(&mode_flags.to_le_bytes());
        out[28..32].copy_from_slice(&(cell_count as u32).to_le_bytes());
    }

    fn encode_rows(state: &InnerState, rows: std::ops::Range<usize>, out: &mut [u8]) {
        let grid = state.term.grid();
        let display_offset = grid.display_offset();
        let cols = state.term.columns();
        let palette = &state.palette;
        let active_search = state.active_search;
        let mut offset = SNAPSHOT_HEADER_BYTES + rows.start * cols * SNAPSHOT_CELL_BYTES;
        let mut contrast = ContrastCache::new(state.min_contrast);
        let mut validation_line = search::SearchLine::default();

        for vrow in rows {
            let line_idx = vrow as i32 - display_offset as i32;
            let row = &grid[Line(line_idx)];
            let source_line = match &state.search_rows {
                Some(origins) => origins.get(row),
                None => Some(line_idx),
            };
            let (row_match_start, row_match_end) = if let Some(line_idx) = source_line.filter(|_| !state.search_matches.is_empty()) {
                let start = state.search_matches.partition_point(|m| m.line < line_idx);
                let count = state.search_matches[start..].partition_point(|m| m.line == line_idx);
                if count > 0 && state.cached_query.is_none() {
                    // Output changed since the find operation. Keep highlights on unchanged
                    // rows, but never paint old column coordinates onto different text.
                    validation_line.read(row);
                    if validation_line.signature() == state.search_matches[start].line_signature {
                        (start, start + count)
                    } else {
                        (0, 0)
                    }
                } else {
                    (start, start + count)
                }
            } else {
                (0, 0)
            };

            let selection = state.selection.and_then(|s| s.columns_on_line(line_idx, cols));
            let mut next_match = row_match_start;
            for col in 0..cols {
                let cell = &row[Column(col)];
                let mut fg = resolve_color(cell.fg, palette, true);
                let mut bg = resolve_color(cell.bg, palette, false);

                let mut flags: u16 = 0;
                if !cell.flags.is_empty() || cell.extra.is_some() {
                    if cell.flags.contains(CellFlags::DIM) {
                        fg = dim_argb(fg);
                    }
                    if cell.flags.contains(CellFlags::INVERSE) {
                        std::mem::swap(&mut fg, &mut bg);
                    }
                    if cell.flags.contains(CellFlags::HIDDEN) {
                        fg = bg;
                    }

                    if cell.flags.contains(CellFlags::BOLD) {
                        flags |= FLAG_BOLD;
                    }
                    if cell.flags.contains(CellFlags::ITALIC) {
                        flags |= FLAG_ITALIC;
                    }
                    if cell.flags.intersects(CellFlags::ALL_UNDERLINES) {
                        flags |= FLAG_UNDERLINE;
                    }
                    if cell.flags.contains(CellFlags::STRIKEOUT) {
                        flags |= FLAG_STRIKEOUT;
                    }
                    if cell.flags.contains(CellFlags::WIDE_CHAR) {
                        flags |= FLAG_WIDE;
                    }
                    if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER) {
                        flags |= FLAG_WIDE_SPACER;
                    }
                    if cell.flags.contains(CellFlags::INVERSE) {
                        flags |= FLAG_INVERSE;
                    }
                    if cell.flags.contains(CellFlags::DIM) {
                        flags |= FLAG_DIM;
                    }
                    if cell.flags.contains(CellFlags::WRAPLINE) {
                        flags |= FLAG_WRAPLINE;
                    }
                    if cell.hyperlink().is_some() {
                        flags |= FLAG_HYPERLINK;
                    }
                }

                if selection.is_some_and(|(first, last)| first <= col && col <= last) {
                    flags |= FLAG_SELECTED;
                    bg = palette.selection_bg;
                }
                while next_match < row_match_end && usize::from(state.search_matches[next_match].end_col) < col {
                    next_match += 1;
                }
                if next_match < row_match_end && usize::from(state.search_matches[next_match].start_col) <= col {
                    let active_here = active_search.is_some_and(|idx| {
                        (next_match..row_match_end).contains(&idx)
                            && usize::from(state.search_matches[idx].start_col) <= col
                            && usize::from(state.search_matches[idx].end_col) >= col
                    });
                    if active_here {
                        flags |= FLAG_SEARCH_ACTIVE;
                        bg = palette.search_active_bg;
                    } else {
                        flags |= FLAG_SEARCH_MATCH;
                        bg = palette.search_match_bg;
                    }
                }

                if !preserves_exact_glyph_colors(cell.c) {
                    let indexed = !matches!(cell.fg, Color::Spec(_)) && !matches!(cell.bg, Color::Spec(_));
                    fg = contrast.adjust(fg, bg, indexed);
                }

                let cell_out = &mut out[offset..offset + SNAPSHOT_CELL_BYTES];
                cell_out[0..4].copy_from_slice(&(cell.c as u32).to_le_bytes());
                cell_out[4..8].copy_from_slice(&fg.to_le_bytes());
                cell_out[8..12].copy_from_slice(&bg.to_le_bytes());
                cell_out[12..16].copy_from_slice(&u32::from(flags).to_le_bytes());
                offset += SNAPSHOT_CELL_BYTES;
            }
        }

    }

    /// Encodes the current visible viewport into a compact binary snapshot.
    /// Returns `None` if `generation == last_generation`.
    pub fn encode_viewport_snapshot(&self, last_generation: u64) -> Option<Vec<u8>> {
        if self.generation() == last_generation {
            return None;
        }
        let mut buf = vec![0u8; self.snapshot_byte_len()];
        loop {
            match self.encode_viewport_snapshot_into(last_generation, &mut buf) {
                SnapshotEncodeResult::Unchanged => return None,
                SnapshotEncodeResult::Written(len) => {
                    buf.truncate(len);
                    return Some(buf);
                }
                SnapshotEncodeResult::BufferTooSmall { needed } => {
                    buf.resize(needed, 0);
                }
            }
        }
    }

    pub fn viewport_text_debug(&self) -> String {
        let state = self.inner.lock();
        let cols = state.term.columns();
        let rows = state.term.screen_lines();
        let grid = state.term.grid();
        let offset = grid.display_offset() as i32;
        let mut out = String::new();
        for vrow in 0..rows {
            let row = &grid[Line(vrow as i32 - offset)];
            let mut line = String::new();
            for col in 0..cols {
                let cell = &row[Column(col)];
                if !cell.flags.contains(CellFlags::WIDE_CHAR_SPACER) {
                    line.push(cell.c);
                }
            }
            out.push_str(line.trim_end());
            out.push('\n');
        }
        out
    }

    pub fn cursor_point(&self) -> Point {
        self.inner.lock().term.grid().cursor.point
    }
}

#[derive(Clone, Copy)]
struct LogicalChar {
    ch: char,
    byte_start: usize,
    byte_end: usize,
    line: i32,
    start_col: usize,
    end_col: usize,
}

struct LogicalLine {
    text: String,
    chars: Vec<LogicalChar>,
}

impl LogicalLine {
    fn index_at(&self, line: i32, col: usize) -> Option<usize> {
        self.chars
            .iter()
            .position(|c| c.line == line && col >= c.start_col && col <= c.end_col)
    }
}

fn logical_line_range(state: &InnerState, line_idx: i32) -> (i32, i32) {
    let cols = state.term.columns();
    if cols == 0 {
        return (line_idx, line_idx);
    }
    let last_col = cols - 1;
    let top = state.term.topmost_line().0;
    let bottom = state.term.bottommost_line().0;
    let grid = state.term.grid();

    let mut first = line_idx.clamp(top, bottom);
    let min_first = (first - 256).max(top);
    while first > min_first
        && grid[Line(first - 1)][Column(last_col)]
            .flags
            .contains(CellFlags::WRAPLINE)
    {
        first -= 1;
    }

    let mut last = line_idx.clamp(top, bottom);
    let max_last = (last + 256).min(bottom);
    while last < max_last
        && grid[Line(last)][Column(last_col)]
            .flags
            .contains(CellFlags::WRAPLINE)
    {
        last += 1;
    }

    (first, last)
}

fn flatten_logical_line(state: &InnerState, first_line: i32, last_line: i32) -> LogicalLine {
    let cols = state.term.columns();
    let grid = state.term.grid();
    let row_count = (last_line - first_line + 1).max(0) as usize;
    let mut text = String::with_capacity(row_count * cols);
    let mut chars = Vec::with_capacity(row_count * cols);

    for line in first_line..=last_line {
        let row = &grid[Line(line)];
        for col in 0..cols {
            let cell = &row[Column(col)];
            if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER)
                || cell.flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }
            let byte_start = text.len();
            text.push(cell.c);
            if let Some(zw) = cell.zerowidth() {
                for &mark in zw {
                    text.push(mark);
                }
            }
            let byte_end = text.len();
            let end_col = if cell.flags.contains(CellFlags::WIDE_CHAR) && col + 1 < cols {
                col + 1
            } else {
                col
            };
            chars.push(LogicalChar {
                ch: cell.c,
                byte_start,
                byte_end,
                line,
                start_col: col,
                end_col,
            });
        }
    }

    LogicalLine { text, chars }
}

fn url_regex() -> &'static Regex {
    static URL_RE: OnceLock<Regex> = OnceLock::new();
    URL_RE.get_or_init(|| {
        Regex::new(
            r#"(?i)(?:https?://|ftp://|ftps://|mailto:|www\.)[^\s<>"'`|\\^\x00-\x1f\x7f\u{3000}-\u{303F}\u{FF00}-\u{FFEF}\u{4E00}-\u{9FFF}]+"#,
        )
        .expect("valid URL regex")
    })
}

fn trim_url_candidate(raw: &str) -> &str {
    let mut s = raw;
    loop {
        let Some(last) = s.chars().next_back() else {
            break;
        };
        let drop_last = match last {
            '.' | ',' | ';' | ':' | '!' | '?' | '\'' | '"' => true,
            ')' => s.matches('(').count() < s.matches(')').count(),
            ']' => s.matches('[').count() < s.matches(']').count(),
            '}' => s.matches('{').count() < s.matches('}').count(),
            _ => false,
        };
        if drop_last {
            s = &s[..s.len() - last.len_utf8()];
        } else {
            break;
        }
    }
    s
}

fn sanitize_external_url(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 4096 {
        return None;
    }
    if trimmed
        .chars()
        .any(|c| c.is_control() || c.is_whitespace())
    {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("http://")
        || lower.starts_with("https://")
        || lower.starts_with("ftp://")
        || lower.starts_with("ftps://")
    {
        let scheme_end = trimmed.find("://")? + 3;
        let rest = &trimmed[scheme_end..];
        let authority = rest.split(['/', '?', '#']).next().unwrap_or("");
        let host = authority.rsplit('@').next().unwrap_or("");
        if host.is_empty() || host == "." {
            return None;
        }
        return Some(trimmed.to_string());
    }
    if lower.starts_with("mailto:") {
        let addr = &trimmed[7..];
        let (local, domain) = addr.split_once('@')?;
        if local.is_empty() || domain.is_empty() || !domain.contains('.') {
            return None;
        }
        return Some(trimmed.to_string());
    }
    if lower.starts_with("www.") {
        let host = trimmed.split(['/', '?', '#']).next().unwrap_or("");
        let after_www = host.get(4..)?;
        if !after_www.contains('.') || after_www.starts_with('.') || after_www.ends_with('.') {
            return None;
        }
        return Some(format!("https://{trimmed}"));
    }
    None
}

fn find_link_coords_locked(
    state: &InnerState,
    line_idx: i32,
    col: usize,
) -> Option<(String, CellCoord, CellCoord)> {
    let cols = state.term.columns();
    let grid = state.term.grid();

    // 1. Explicit OSC 8 hyperlink attached to the cell.
    if let Some(target_link) = grid[Line(line_idx)][Column(col)].hyperlink() {
        let safe_url = sanitize_external_url(target_link.uri())?;
        let top = state.term.topmost_line().0;
        let bottom = state.term.bottommost_line().0;
        let min_line = (line_idx - 16).max(top);
        let max_line = (line_idx + 16).min(bottom);

        let mut start_line = line_idx;
        let mut start_col = col;
        loop {
            let (prev_line, prev_col) = if start_col > 0 {
                (start_line, start_col - 1)
            } else if start_line > min_line {
                (start_line - 1, cols - 1)
            } else {
                break;
            };
            if grid[Line(prev_line)][Column(prev_col)].hyperlink().as_ref() == Some(&target_link) {
                start_line = prev_line;
                start_col = prev_col;
            } else {
                break;
            }
        }

        let mut end_line = line_idx;
        let mut end_col = col;
        loop {
            let (next_line, next_col) = if end_col + 1 < cols {
                (end_line, end_col + 1)
            } else if end_line < max_line {
                (end_line + 1, 0)
            } else {
                break;
            };
            if grid[Line(next_line)][Column(next_col)].hyperlink().as_ref() == Some(&target_link) {
                end_line = next_line;
                end_col = next_col;
            } else {
                break;
            }
        }

        return Some((
            safe_url,
            CellCoord {
                line: start_line,
                col: start_col,
            },
            CellCoord {
                line: end_line,
                col: end_col,
            },
        ));
    }

    // 2. Plain-text URL sniffed across the logical wrapped line.
    let (first_line, last_line) = logical_line_range(state, line_idx);
    let logical = flatten_logical_line(state, first_line, last_line);
    let target_idx = logical.index_at(line_idx, col)?;
    let target_byte = logical.chars[target_idx].byte_start;

    for m in url_regex().find_iter(&logical.text) {
        if m.start() > target_byte {
            break;
        }
        let candidate = trim_url_candidate(m.as_str());
        let end_byte = m.start() + candidate.len();
        if target_byte < m.start() || target_byte >= end_byte {
            continue;
        }
        // Avoid matching `www.` in the middle of an identifier like `mywww.foo.com`.
        if candidate.to_ascii_lowercase().starts_with("www.") && m.start() > 0 {
            if let Some(prev) = logical.text[..m.start()].chars().next_back() {
                if prev.is_ascii_alphanumeric() || prev == '_' || prev == '-' || prev == '.' {
                    continue;
                }
            }
        }
        let Some(safe_url) = sanitize_external_url(candidate) else {
            continue;
        };
        let first_char = logical.chars.iter().find(|c| c.byte_start >= m.start())?;
        let last_char = logical.chars.iter().rfind(|c| c.byte_end <= end_byte)?;
        return Some((
            safe_url,
            CellCoord {
                line: first_char.line,
                col: first_char.start_col,
            },
            CellCoord {
                line: last_char.line,
                col: last_char.end_col,
            },
        ));
    }

    None
}

fn word_span_at_locked(
    state: &InnerState,
    line_idx: i32,
    col: usize,
) -> Option<(CellCoord, CellCoord)> {
    let cols = state.term.columns();
    if cols == 0 {
        return None;
    }
    let mut col = col.min(cols - 1);
    {
        let grid = state.term.grid();
        let cell = &grid[Line(line_idx)][Column(col)];
        if (cell.flags.contains(CellFlags::WIDE_CHAR_SPACER)
            || cell.flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER))
            && col > 0
        {
            col -= 1;
        }
    }

    // If double-clicking inside an explicit OSC 8 link or detected URL, select the full link.
    if let Some((_, start, end)) = find_link_coords_locked(state, line_idx, col) {
        return Some((start, end));
    }

    let (first_line, last_line) = logical_line_range(state, line_idx);
    let logical = flatten_logical_line(state, first_line, last_line);
    let target_idx = logical.index_at(line_idx, col)?;
    let target_char = logical.chars[target_idx].ch;
    let target_class = word_char_class(target_char);
    if target_class == WordClass::Whitespace {
        return None;
    }

    let mut start_idx = target_idx;
    while start_idx > 0
        && same_word_class(logical.chars[start_idx - 1].ch, target_char, target_class)
    {
        start_idx -= 1;
    }
    let mut end_idx = target_idx;
    while end_idx + 1 < logical.chars.len()
        && same_word_class(logical.chars[end_idx + 1].ch, target_char, target_class)
    {
        end_idx += 1;
    }

    let first = logical.chars[start_idx];
    let last = logical.chars[end_idx];
    Some((
        CellCoord {
            line: first.line,
            col: first.start_col,
        },
        CellCoord {
            line: last.line,
            col: last.end_col,
        },
    ))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum WordClass {
    Whitespace,
    AsciiWord,
    UnicodeWord,
    Symbol,
}

fn word_char_class(ch: char) -> WordClass {
    if ch.is_whitespace() || ch == '\0' {
        WordClass::Whitespace
    } else if ch.is_ascii_alphanumeric()
        || matches!(ch, '_' | '-' | '.' | '/' | '~' | '@' | '+' | '%' | '$' | '#')
    {
        WordClass::AsciiWord
    } else if !ch.is_ascii() && ch.is_alphanumeric() {
        WordClass::UnicodeWord
    } else {
        WordClass::Symbol
    }
}

fn same_word_class(candidate: char, anchor: char, anchor_class: WordClass) -> bool {
    let class = word_char_class(candidate);
    if class != anchor_class {
        return false;
    }
    if anchor_class == WordClass::Symbol {
        candidate == anchor
    } else {
        true
    }
}

/// Graphic glyphs whose `fg` and `bg` encode adjacent pixel colors or seamless
/// segment transitions (half-blocks, shades, quadrants, legacy sextants/wedges,
/// and Powerline separators) must keep their exact RGB colors instead of being
/// rewritten by `minimum_contrast`.
#[inline]
fn preserves_exact_glyph_colors(ch: char) -> bool {
    matches!(
        ch,
        '\u{2580}'..='\u{259F}'
            | '\u{1FB00}'..='\u{1FB9F}'
            | '\u{E0B0}'..='\u{E0D7}'
    )
}

fn resolve_color(color: Color, palette: &TerminalPalette, _is_fg: bool) -> u32 {
    match color {
        Color::Spec(rgb) => {
            0xFF00_0000 | (u32::from(rgb.r) << 16) | (u32::from(rgb.g) << 8) | u32::from(rgb.b)
        }
        Color::Indexed(idx) => indexed_color_to_argb(idx, palette),
        Color::Named(named) => match named {
            NamedColor::Black => palette.ansi[0],
            NamedColor::Red => palette.ansi[1],
            NamedColor::Green => palette.ansi[2],
            NamedColor::Yellow => palette.ansi[3],
            NamedColor::Blue => palette.ansi[4],
            NamedColor::Magenta => palette.ansi[5],
            NamedColor::Cyan => palette.ansi[6],
            NamedColor::White => palette.ansi[7],
            NamedColor::BrightBlack => palette.ansi[8],
            NamedColor::BrightRed => palette.ansi[9],
            NamedColor::BrightGreen => palette.ansi[10],
            NamedColor::BrightYellow => palette.ansi[11],
            NamedColor::BrightBlue => palette.ansi[12],
            NamedColor::BrightMagenta => palette.ansi[13],
            NamedColor::BrightCyan => palette.ansi[14],
            NamedColor::BrightWhite => palette.ansi[15],
            NamedColor::Foreground | NamedColor::BrightForeground => palette.fg,
            NamedColor::DimForeground => dim_argb(palette.fg),
            NamedColor::Background => palette.bg,
            NamedColor::Cursor => palette.cursor,
            NamedColor::DimBlack => dim_argb(palette.ansi[0]),
            NamedColor::DimRed => dim_argb(palette.ansi[1]),
            NamedColor::DimGreen => dim_argb(palette.ansi[2]),
            NamedColor::DimYellow => dim_argb(palette.ansi[3]),
            NamedColor::DimBlue => dim_argb(palette.ansi[4]),
            NamedColor::DimMagenta => dim_argb(palette.ansi[5]),
            NamedColor::DimCyan => dim_argb(palette.ansi[6]),
            NamedColor::DimWhite => dim_argb(palette.ansi[7]),
        },
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn clearing_only_an_existing_selection_invalidates_the_frame() {
        let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
        let original = vt.generation();
        assert_eq!(vt.clear_selection(), None);
        assert_eq!(vt.generation(), original);
        vt.set_viewport_selection(0, 0, 0, 1);
        assert_eq!(vt.clear_selection(), Some(original + 2));
        assert_eq!(vt.clear_selection(), None);
    }

    #[test]
    fn headless_vt_digests_massive_background_stream_without_backlog() {
        let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.set_visible(false);

        // Feed 2 MiB of scrolling output + CJK while hidden.
        let chunk = "line output 中文测试 0123456789abcdef\r\n".repeat(128);
        for _ in 0..400 {
            vt.advance(chunk.as_bytes());
        }
        vt.advance(b"\x1b[38;2;94;196;166mFINAL_TAIL_MARKER\x1b[0m\r\n");

        // Wake up: single snapshot immediately reflects the final viewport.
        let gen = vt.set_visible(true);
        let snap = vt.encode_viewport_snapshot(0).expect("snapshot expected");
        assert_eq!(snap.len(), SNAPSHOT_HEADER_BYTES + 80 * 24 * SNAPSHOT_CELL_BYTES);
        assert!(vt.encode_viewport_snapshot(gen).is_none());
        assert!(vt.viewport_text_debug().contains("FINAL_TAIL_MARKER"));
    }

    #[test]
    fn search_and_selection_work_across_cjk_and_scrollback() {
        let vt = HeadlessTerminal::new(60, 10, TerminalAppearance::from_theme("obsidian-gold"), None);
        vt.advance("你好世界 hello ORBIT_FIND_ME\r\n第二行测试\r\n".as_bytes());

        let result = vt.search(
            &SearchQuery {
                pattern: "orbit_find_me".into(),
                case_sensitive: false,
                regex: false,
                whole_word: true,
            },
            0,
        );
        assert_eq!(result.total, 1);
        assert_eq!(result.active_index, 0);

        vt.set_viewport_selection(0, 0, 0, 14);
        let selected = vt.extract_selection_text();
        assert!(selected.contains("你好世界 hello"));
    }

    #[test]
    fn alternating_native_slots_match_full_snapshots_and_report_cursor_only_changes() {
        let vt = HeadlessTerminal::new(40, 12, TerminalAppearance::from_theme("orbit-vivid"), None);
        let mut previous = Vec::new();
        let mut spare = Vec::new();
        let mut generation = 0;
        let mut pull = |force: bool| {
            let len = vt.snapshot_byte_len();
            let mask_bytes = vt.inner.lock().term.screen_lines().div_ceil(8);
            let trailer = len + mask_bytes;
            spare.resize(trailer + 12, 0);
            let base = if force { 0 } else { generation };
            assert_eq!(vt.try_update_viewport(base, &previous, &mut spare[..8]),
                Some(SnapshotEncodeResult::BufferTooSmall { needed: trailer + 12 }));
            assert_eq!(vt.try_update_viewport(base, &previous, &mut spare),
                Some(SnapshotEncodeResult::Written(trailer + 12)));
            let reference = vt.encode_viewport_snapshot(0).unwrap();
            assert_eq!(&spare[..len], reference.as_slice());
            let first = u16::from_le_bytes(spare[trailer + 8..trailer + 10].try_into().unwrap());
            let end = u16::from_le_bytes(spare[trailer + 10..trailer + 12].try_into().unwrap());
            if spare[trailer..trailer + 8] != [0; 8] {
                let stride = usize::from(u16::from_le_bytes(spare[8..10].try_into().unwrap())) * SNAPSHOT_CELL_BYTES;
                for (row, cells) in spare[SNAPSHOT_HEADER_BYTES..len].chunks_exact(stride).enumerate() {
                    let start = SNAPSHOT_HEADER_BYTES + row * stride;
                    assert_eq!(spare[len + row / 8] & (1 << (row % 8)) != 0,
                        cells != &previous[start..start + stride], "row {row}");
                }
            }
            generation = u64::from_le_bytes(spare[..8].try_into().unwrap());
            std::mem::swap(&mut previous, &mut spare);
            (first, end)
        };
        assert_eq!(pull(true), (0, 12));
        vt.advance(b"\x1b[2;3H");
        assert_eq!(pull(false), (0, 0));
        vt.advance("中文".as_bytes());
        assert_eq!(pull(false), (1, 2));
        vt.advance(b"\x1b[2;3Hab\x1b[8;4Hxyz");
        assert_eq!(pull(false), (1, 8));
        vt.advance(b"\x1b[8;4H\x1b[K");
        assert_eq!(pull(false), (7, 8));
        vt.set_viewport_selection(0, 0, 2, 4);
        assert_eq!(pull(false), (0, 3));
        vt.set_viewport_selection(0, 0, 2, 7);
        assert_eq!(pull(false), (2, 3));
        vt.clear_selection();
        pull(false);
        vt.search(&SearchQuery { pattern: "ab".into(), case_sensitive: true, regex: false, whole_word: false }, 1);
        pull(false);
        vt.advance(&b"abcdefgh\r\n".repeat(20));
        pull(false);
        vt.scroll(5);
        pull(false);
        vt.advance(b"\x1b[3;1Hnew");
        assert_eq!(pull(false), (7, 8));
        vt.advance(b"\x1b[11;1Hoffscreen");
        assert_eq!(pull(false), (0, 0));
        vt.set_viewport_selection(5, 8, 4, 2);
        assert_eq!(pull(false), (4, 6));
        vt.clear_selection();
        assert_eq!(pull(false), (4, 6));
        vt.scroll_to_bottom();
        pull(false);
        vt.advance(b"\x1b[2J\x1b[2;1Hmatch\x1b[9;1Hmatch");
        pull(false);
        let query = SearchQuery { pattern: "match".into(), case_sensitive: true, regex: false, whole_word: false };
        vt.search(&query, 0);
        assert_eq!(pull(false), (1, 9));
        vt.search(&query, 1);
        assert_eq!(pull(false), (1, 9));
        vt.search(&SearchQuery { pattern: String::new(), ..query }, 0);
        assert_eq!(pull(false), (1, 9));
        vt.advance(b"\x1b[?1049h\x1b[Halt");
        pull(false);
        vt.advance(b"\x1b[?1049l");
        pull(false);
        vt.resize(60, 8);
        pull(false);
        vt.resize(30, 16); // same capacity, different row boundaries
        pull(false);
        vt.set_appearance(TerminalAppearance::from_theme("jade-ink"));
        assert_eq!(pull(false), (0, 16));
        vt.advance(b"\x1b[2J\x1b[Hpane A\x1b[8;1Hunchanged\x1b[16;1Hstatus A");
        pull(false);
        // tmux can replay stable pane contents while updating the top and status rows.
        vt.advance(b"\x1b[2J\x1b[Hpane B\x1b[8;1Hunchanged\x1b[16;1Hstatus B");
        assert_eq!(pull(false), (0, 16));
        let len = vt.snapshot_byte_len();
        assert_eq!(&previous[len..len + 2], &[1, 0x80]);
        assert_ne!(&previous[len + 2..len + 10], &[0; 8]);
    }

    #[test]
    fn benchmark_truecolor_stream_and_sparse_updates() {
        use std::fmt::Write;
        use std::time::{Duration, Instant};

        let vt = HeadlessTerminal::new(200, 60, TerminalAppearance::from_theme("orbit-vivid"), None);
        let mut previous = vec![0; vt.snapshot_byte_len() + 60_usize.div_ceil(8) + 12];
        let mut next = previous.clone();
        let mut generation = 0;
        let mut reference = vec![0; vt.snapshot_byte_len()];
        for workload in ["truecolor", "cursor", "one_row"] {
            let mut parse = Duration::ZERO;
            let mut encode = Duration::ZERO;
            let mut full = Duration::ZERO;
            for frame in 0..60 {
                let mut data = String::new();
                match workload {
                    "truecolor" => {
                        for row in 0..60 {
                            write!(data, "\x1b[{};1H", row + 1).unwrap();
                            for col in 0..200 {
                                write!(data, "\x1b[38;2;{};{};{}mX",
                                    (frame + col) % 256, (row * 3 + col) % 256, (frame * 5 + row) % 256).unwrap();
                            }
                        }
                    }
                    "cursor" => write!(data, "\x1b[4;{}H", frame + 1).unwrap(),
                    _ => write!(data, "\x1b[4;1H{frame:02}").unwrap(),
                }
                let t = Instant::now();
                vt.advance(data.as_bytes());
                parse += t.elapsed();
                let t = Instant::now();
                assert_eq!(vt.try_update_viewport(generation, &previous, &mut next),
                    Some(SnapshotEncodeResult::Written(next.len())));
                encode += t.elapsed();
                let t = Instant::now();
                assert_eq!(vt.encode_viewport_snapshot_into(generation, &mut reference),
                    SnapshotEncodeResult::Written(reference.len()));
                full += t.elapsed();
                assert_eq!(&next[..reference.len()], &reference);
                generation = vt.generation();
                if workload == "cursor" {
                    assert_eq!(&next[next.len() - 4..], &[0; 4]);
                }
                std::mem::swap(&mut next, &mut previous);
            }
            println!("{workload} 200x60: VT advance {:.1} us, native snapshot {:.1} us, full reference {:.1} us/frame",
                parse.as_secs_f64() * 1e6 / 60.0, encode.as_secs_f64() * 1e6 / 60.0, full.as_secs_f64() * 1e6 / 60.0);
        }
    }

    #[test]
    fn encode_viewport_snapshot_into_reuses_caller_buffer_accurately() {
        let vt = HeadlessTerminal::new(200, 60, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.advance("\x1b[1;38;2;212;175;99mGraphite Orbit 终端直写缓冲测试\x1b[0m\r\n".as_bytes());
        let expected_len = SNAPSHOT_HEADER_BYTES + 200 * 60 * SNAPSHOT_CELL_BYTES;

        let mut tiny = [0u8; 64];
        assert_eq!(
            vt.encode_viewport_snapshot_into(0, &mut tiny),
            SnapshotEncodeResult::BufferTooSmall {
                needed: expected_len
            }
        );

        let mut caller_buf = vec![0xAAu8; expected_len + 128];
        assert_eq!(
            vt.encode_viewport_snapshot_into(0, &mut caller_buf),
            SnapshotEncodeResult::Written(expected_len)
        );
        let owned = vt.encode_viewport_snapshot(0).expect("snapshot expected");
        assert_eq!(&caller_buf[..expected_len], owned.as_slice());

        let cur_gen = vt.generation();
        assert_eq!(
            vt.encode_viewport_snapshot_into(cur_gen, &mut caller_buf),
            SnapshotEncodeResult::Unchanged
        );

        // Benchmark 300 continuous scrolling frames on 200x60 (~192 KB/frame).
        let line = "\x1b[32m[INFO]\x1b[0m scrolling benchmark frame 中文宽字符 0123456789abcdef\r\n";
        let start = std::time::Instant::now();
        let mut last_gen = cur_gen;
        for _ in 0..300 {
            vt.advance(line.as_bytes());
            match vt.encode_viewport_snapshot_into(last_gen, &mut caller_buf) {
                SnapshotEncodeResult::Written(len) => {
                    assert_eq!(len, expected_len);
                    last_gen = u64::from_le_bytes(caller_buf[0..8].try_into().unwrap());
                }
                other => panic!("unexpected snapshot result: {other:?}"),
            }
        }
        let elapsed = start.elapsed();
        println!(
            "200x60 (192 KB/frame) x 300 scrolling frames direct-into-buffer: {:?} ({:.1} us/frame, 0 Rust heap allocs)",
            elapsed,
            elapsed.as_secs_f64() * 1e6 / 300.0
        );
    }

    #[test]
    fn eof_commits_unterminated_sync_exactly_once() {
        let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
        let before = vt.generation();
        assert!(!vt.advance_stream(b"\x1b[?2026hFINAL_MARKER").dirty);
        assert_eq!(vt.finish_stream(), before + 1);
        assert!(vt.viewport_text_debug().contains("FINAL_MARKER"));
        assert_eq!(vt.finish_stream(), before + 1);
        assert_eq!(vt.flush_expired_sync(), None);
    }

    #[test]
    fn osc7_handles_every_split_and_ignores_unrelated_escapes() {
        let seq = b"text\x1b[31mcolor\x1b[0m\x1b]7;file://host/home/test\x1b\\";
        for i in 0..=seq.len() {
            let mut tracker = Osc7Tracker::default();
            tracker.advance(&seq[..i]);
            tracker.advance(&seq[i..]);
            assert_eq!(tracker.cwd.as_deref(), Some("/home/test"), "split {i}");
        }
    }

    #[test]
    fn dec_2026_synchronized_output_holds_intermediate_frames_until_esu() {
        let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
        let gen0 = vt.generation();

        // Begin synchronized update (?2026h) and send partial TUI redraw across two chunks.
        let out1 = vt.advance_stream(b"\x1b[?2026h\x1b[2J\x1b[HPARTIAL_FRAME_");
        assert!(!out1.dirty);
        assert_eq!(out1.generation, gen0);
        assert!(out1.sync_deadline.is_some());
        assert!(!vt.viewport_text_debug().contains("PARTIAL_FRAME_"));

        let out2 = vt.advance_stream(b"STILL_BUFFERING");
        assert!(!out2.dirty);
        assert_eq!(out2.generation, gen0);
        assert!(out2.sync_deadline.is_some());

        // End synchronized update (?2026l): atomic commit bumps generation once.
        let out3 = vt.advance_stream(b"_ATOMIC_DONE\x1b[?2026l");
        assert!(out3.dirty);
        assert_eq!(out3.generation, gen0 + 1);
        assert!(out3.sync_deadline.is_none());
        assert!(vt.viewport_text_debug().contains("PARTIAL_FRAME_STILL_BUFFERING_ATOMIC_DONE"));
    }

    #[test]
    fn tracks_osc7_working_dir_and_falls_back_to_prompt_cwd() {
        let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
        assert_eq!(vt.current_working_dir(), None);

        // Prompt-based fallback when shell has not emitted OSC 7.
        vt.advance(b"ubuntu@prod-web:/var/www/html$ ");
        assert_eq!(vt.current_working_dir().as_deref(), Some("/var/www/html"));

        // Split-chunk OSC 7 with percent-encoded UTF-8 overrides prompt heuristic.
        vt.advance(b"\x1b]7;file://prod-web/srv/releases/%E4%B8%AD");
        vt.advance(b"%E6%96%87\x07\r\nubuntu@prod-web:~/other$ ");
        assert_eq!(vt.current_working_dir().as_deref(), Some("/srv/releases/中文"));
    }

    #[test]
    fn word_and_line_selection_handle_wrapped_lines_urls_and_cjk() {
        let vt = HeadlessTerminal::new(24, 8, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.advance("See (https://example.com/path_(1)), 你好世界! done\r\nnext line\r\n".as_bytes());

        // Double-clicking inside a wrapped URL selects the entire URL across wrap rows.
        assert!(vt.select_word_at(0, 10).is_some());
        assert_eq!(
            vt.extract_selection_text(),
            "https://example.com/path_(1)"
        );

        // Double-clicking a CJK word selects contiguous CJK characters without trailing punctuation.
        assert!(vt.select_word_at(1, 13).is_some());
        assert_eq!(vt.extract_selection_text(), "你好世界");

        // Triple-clicking selects the entire soft-wrapped logical line.
        vt.select_line_at(1);
        assert_eq!(
            vt.extract_selection_text(),
            "See (https://example.com/path_(1)), 你好世界! done"
        );
    }

    #[test]
    fn link_at_detects_wrapped_plain_urls_and_osc8_hyperlinks() {
        let vt = HeadlessTerminal::new(20, 8, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.advance(b"go https://orbit.dev/docs/v1/guide?a=1&b=2.\r\n");
        vt.advance(b"\x1b]8;;https://docs.rs/alacritty_terminal\x07API Docs\x1b]8;;\x07 ok\r\n");
        vt.advance(b"\x1b]8;;javascript:alert(1)\x07Unsafe\x1b]8;;\x07\r\n");

        // Wrapped plain-text URL spans rows 0..=2 and strips trailing period.
        let hit = vt.link_at(1, 3).expect("wrapped URL should be detected");
        assert_eq!(hit.url, "https://orbit.dev/docs/v1/guide?a=1&b=2");
        assert!(hit.spans.len() >= 2);

        // Snapshot encodes FLAG_WRAPLINE on wrapped row ends and FLAG_HYPERLINK on OSC 8 cells.
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let row0_last_off = SNAPSHOT_HEADER_BYTES + 19 * SNAPSHOT_CELL_BYTES;
        let row0_last_flags = u16::from_le_bytes(snap[row0_last_off + 12..row0_last_off + 14].try_into().unwrap());
        assert_ne!(row0_last_flags & FLAG_WRAPLINE, 0);

        // OSC 8 hyperlink returns target URI even though visible text is "API Docs".
        let osc_row = 3;
        let osc_hit = vt.link_at(osc_row, 2).expect("OSC 8 link expected");
        assert_eq!(osc_hit.url, "https://docs.rs/alacritty_terminal");
        assert_eq!(osc_hit.spans, vec![TerminalLinkSpan { row: osc_row, start_col: 0, end_col: 7 }]);

        let osc_cell_off = SNAPSHOT_HEADER_BYTES + (osc_row as usize * 20 + 2) * SNAPSHOT_CELL_BYTES;
        let osc_flags = u16::from_le_bytes(snap[osc_cell_off + 12..osc_cell_off + 14].try_into().unwrap());
        assert_ne!(osc_flags & FLAG_HYPERLINK, 0);

        // Dangerous schemes like javascript: are rejected even in OSC 8 hyperlinks.
        assert_eq!(vt.link_at(osc_row + 1, 1), None);
    }

    #[test]
    fn prepare_for_input_scrolls_to_bottom_and_avoids_redundant_redraws() {
        let vt = HeadlessTerminal::new(32, 6, TerminalAppearance::from_theme("obsidian-gold"), None);
        for i in 0..24 {
            vt.advance(format!("line {i:02}\r\n").as_bytes());
        }
        let bottom_snap = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(u32::from_le_bytes(bottom_snap[12..16].try_into().unwrap()), 0);
        // Already at bottom with no selection -> no-op, no generation bump.
        assert_eq!(vt.prepare_for_input(true, true), None);

        let before = vt.generation();
        assert_eq!(vt.scroll(-3), None);
        assert_eq!(vt.generation(), before);

        // Scroll up into scrollback history, then prepare for input -> snaps to bottom.
        vt.scroll(8);
        let scrolled_snap = vt.encode_viewport_snapshot(0).unwrap();
        assert!(u32::from_le_bytes(scrolled_snap[12..16].try_into().unwrap()) > 0);

        assert!(vt.prepare_for_input(true, true).is_some());
        let snapped = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(u32::from_le_bytes(snapped[12..16].try_into().unwrap()), 0);
        assert_eq!(vt.prepare_for_input(false, true), None);
    }

    #[test]
    fn snapshot_exposes_mouse_protocol_and_alternate_scroll_modes() {
        let vt = HeadlessTerminal::new(80, 24, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.advance(b"\x1b[?1002h\x1b[?1006h\x1b[?1007h\x1b[?1049h");
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let flags = u16::from_le_bytes(snap[26..28].try_into().unwrap());
        assert_ne!(flags & MODE_MOUSE_REPORT, 0);
        assert_ne!(flags & MODE_MOUSE_DRAG, 0);
        assert_ne!(flags & MODE_MOUSE_SGR, 0);
        assert_ne!(flags & MODE_ALTERNATE_SCROLL, 0);
        assert_ne!(flags & MODE_ALT_SCREEN, 0);

        vt.advance(b"\x1b[?1002l\x1b[?1003h\x1b[?1006l\x1b[?1005h\x1b[?1007l");
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let flags = u16::from_le_bytes(snap[26..28].try_into().unwrap());
        assert_eq!(flags & MODE_MOUSE_DRAG, 0);
        assert_ne!(flags & MODE_MOUSE_MOTION, 0);
        assert_eq!(flags & MODE_MOUSE_SGR, 0);
        assert_ne!(flags & MODE_MOUSE_UTF8, 0);
        assert_eq!(flags & MODE_ALTERNATE_SCROLL, 0);
    }

    #[test]
    fn clear_and_reset_terminal_restore_hidden_cursor_and_stuck_tui_modes() {
        let vt = HeadlessTerminal::new(32, 6, TerminalAppearance::from_theme("obsidian-gold"), None);
        vt.advance(b"hello\x1b[?25l");
        let hidden = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(hidden[25], 0, "DECTCEM ?25l should hide cursor");

        vt.clear();
        let after_clear = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(after_clear[25], 1, "clear() should restore cursor visibility");

        // Enter alt screen, hide cursor, enable mouse reporting + bracketed paste.
        vt.advance(b"\x1b[?1049h\x1b[?25l\x1b[?1000h\x1b[?2004h");
        let wedged = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(wedged[25], 0);
        let wedged_flags = u16::from_le_bytes(wedged[26..28].try_into().unwrap());
        assert_ne!(wedged_flags & MODE_ALT_SCREEN, 0);
        assert_ne!(wedged_flags & MODE_MOUSE_REPORT, 0);
        assert_ne!(wedged_flags & MODE_BRACKETED_PASTE, 0);

        vt.reset_terminal();
        let restored = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(restored[25], 1, "reset_terminal() should restore cursor visibility");
        let restored_flags = u16::from_le_bytes(restored[26..28].try_into().unwrap());
        assert_eq!(restored_flags & MODE_ALT_SCREEN, 0);
        assert_eq!(restored_flags & MODE_MOUSE_REPORT, 0);
        assert_eq!(restored_flags & MODE_BRACKETED_PASTE, 0);
    }

    #[test]
    fn osc52_clipboard_store_decodes_utf8_and_blocks_reads_or_oversized_payloads() {
        let copied = Arc::new(Mutex::new(Vec::<String>::new()));
        let pty_replies = Arc::new(Mutex::new(Vec::<String>::new()));
        let copied_cb = Arc::clone(&copied);
        let replies_cb = Arc::clone(&pty_replies);

        let vt = HeadlessTerminal::new_with_callbacks(
            80,
            24,
            TerminalAppearance::from_theme("obsidian-gold"),
            Some(Arc::new(move |reply| replies_cb.lock().push(reply))),
            Some(Arc::new(move |text| copied_cb.lock().push(text))),
        );

        // BEL-terminated UTF-8 OSC 52 copy to system clipboard (`c`).
        vt.advance(b"\x1b]52;c;aGVsbG8g5L2g5aW9\x07");
        // ST-terminated OSC 52 copy to selection (`s`, emitted by tmux on some configs).
        vt.advance(b"\x1b]52;s;dG11eA==\x1b\\");
        // Empty payload must NOT wipe local clipboard.
        vt.advance(b"\x1b]52;c;\x07");
        // Read query (`?`) must be rejected (Osc52::OnlyCopy) with zero PTY replies.
        vt.advance(b"\x1b]52;c;?\x07");
        // Oversized (> 1 MiB decoded) payload must be dropped.
        let mut oversized = Vec::with_capacity(1_400_010);
        oversized.extend_from_slice(b"\x1b]52;c;");
        oversized.resize(oversized.len() + 1_400_000, b'A');
        oversized.push(0x07);
        vt.advance(&oversized);

        assert_eq!(*copied.lock(), vec!["hello 你好".to_string(), "tmux".to_string()]);
        assert!(pty_replies.lock().is_empty());
    }

    #[test]
    fn snapshot_exposes_has_selection_mode_flag() {
        let vt = HeadlessTerminal::new(32, 6, TerminalAppearance::from_theme("obsidian-gold"), None);
        vt.advance(b"hello tmux\r\n");

        let read_flags = |snap: &[u8]| u16::from_le_bytes(snap[26..28].try_into().unwrap());

        let initial = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(read_flags(&initial) & MODE_HAS_SELECTION, 0);

        vt.set_viewport_selection(0, 0, 0, 4);
        let selected = vt.encode_viewport_snapshot(0).unwrap();
        assert_ne!(read_flags(&selected) & MODE_HAS_SELECTION, 0);

        vt.clear_selection();
        let cleared = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(read_flags(&cleared) & MODE_HAS_SELECTION, 0);

        vt.select_all();
        let all_selected = vt.encode_viewport_snapshot(0).unwrap();
        assert_ne!(read_flags(&all_selected) & MODE_HAS_SELECTION, 0);

        assert!(vt.prepare_for_input(true, false).is_some());
        let after_input = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(read_flags(&after_input) & MODE_HAS_SELECTION, 0);
    }

    #[test]
    fn minimum_contrast_preserves_exact_colors_on_block_art_and_powerline_glyphs() {
        let appearance = TerminalAppearance::from_theme("orbit-vivid");
        assert!(appearance.minimum_contrast >= 4.5);
        let vt = HeadlessTerminal::new(20, 4, appearance, None);
        // Adjacent orange gradient half-block (`▀`) has contrast ~1.01; plain text `A`
        // with the exact same pair must still be contrast-adjusted for legibility.
        vt.advance(
            "\x1b[38;2;242;146;46m\x1b[48;2;246;145;46m▀▄░\u{1FB00}\u{E0B0}A\x1b[0m"
                .as_bytes(),
        );
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let cell_colors = |col: usize| -> (u32, u32) {
            let off = SNAPSHOT_HEADER_BYTES + col * SNAPSHOT_CELL_BYTES;
            let fg = u32::from_le_bytes(snap[off + 4..off + 8].try_into().unwrap());
            let bg = u32::from_le_bytes(snap[off + 8..off + 12].try_into().unwrap());
            (fg, bg)
        };

        let expected_fg = 0xFFF2_922E;
        let expected_bg = 0xFFF6_912E;
        for col in 0..5 {
            assert_eq!(
                cell_colors(col),
                (expected_fg, expected_bg),
                "graphic cell at col {col} should keep exact fg/bg without contrast distortion"
            );
        }
        let (text_fg, text_bg) = cell_colors(5);
        assert_eq!(text_bg, expected_bg);
        assert_ne!(text_fg, expected_fg, "regular text must still honor minimum_contrast");
    }

    #[test]
    fn resize_if_changed_ignores_identical_dimensions_and_preserves_state() {
        let vt = HeadlessTerminal::new(40, 10, TerminalAppearance::from_theme("orbit-vivid"), None);
        for i in 0..40 {
            vt.advance(format!("line {i}\r\n").as_bytes());
        }
        vt.scroll(8);
        vt.set_viewport_selection(0, 0, 0, 5);
        let gen_before = vt.generation();

        assert_eq!(vt.resize_if_changed(40, 10), None);
        assert_eq!(vt.generation(), gen_before);
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let display_offset = u32::from_le_bytes(snap[12..16].try_into().unwrap());
        let flags = u16::from_le_bytes(snap[26..28].try_into().unwrap());
        assert_eq!(display_offset, 8);
        assert_ne!(flags & MODE_HAS_SELECTION, 0);

        let resized_gen = vt.resize_if_changed(44, 12);
        assert!(resized_gen.is_some());
        assert!(resized_gen.unwrap() > gen_before);
    }

    #[test]
    fn selection_snaps_wide_cjk_boundaries_without_dropping_chars() {
        let vt = HeadlessTerminal::new(20, 4, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.advance("你好世界abc\r\n".as_bytes());

        // Start on right half (WIDE_CHAR_SPACER, col 1) of '你' and end on left half (col 4) of '世'.
        vt.set_viewport_selection(0, 1, 0, 4);
        assert_eq!(vt.extract_selection_text(), "你好世");
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let is_selected = |col: usize| -> bool {
            let off = SNAPSHOT_HEADER_BYTES + col * SNAPSHOT_CELL_BYTES;
            let flags = u16::from_le_bytes(snap[off + 12..off + 14].try_into().unwrap());
            (flags & FLAG_SELECTED) != 0
        };
        for col in 0..=5 {
            assert!(is_selected(col), "col {col} must be highlighted as part of wide CJK span");
        }
        assert!(!is_selected(6));

        // Reverse drag right-to-left ending on spacer col 1 must still include '你'.
        vt.set_viewport_selection(0, 5, 0, 1);
        assert_eq!(vt.extract_selection_text(), "你好世");

        // Single-cell selection on right half of '你' snaps to the full wide glyph.
        vt.set_viewport_selection(0, 1, 0, 1);
        assert_eq!(vt.extract_selection_text(), "你");
    }

    #[test]
    fn selection_tracks_live_scrollback_and_clears_on_alt_screen() {
        let vt = HeadlessTerminal::new(32, 6, TerminalAppearance::from_theme("orbit-vivid"), None);
        for i in 0..6 {
            vt.advance(format!("LINE_{i:02}\r\n").as_bytes());
        }
        // Row 0 currently holds LINE_01 (after 6 newlines on 6-row screen, LINE_00 scrolled to -1).
        let row0_before = {
            vt.set_viewport_selection(0, 0, 0, 6);
            vt.extract_selection_text()
        };
        assert_eq!(row0_before, "LINE_01");

        // Stream 5 more lines -> LINE_01 scrolls up 5 rows into scrollback.
        for i in 6..11 {
            vt.advance(format!("LINE_{i:02}\r\n").as_bytes());
        }
        assert_eq!(
            vt.extract_selection_text(),
            "LINE_01",
            "selection must rotate with scrolled output instead of copying newer text"
        );

        let read_flags = |snap: &[u8]| u16::from_le_bytes(snap[26..28].try_into().unwrap());
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        assert_ne!(read_flags(&snap) & MODE_HAS_SELECTION, 0);

        // Entering alternate screen clears main-screen selection.
        vt.advance(b"\x1b[?1049h\x1b[HALT_TEXT");
        assert_eq!(vt.extract_selection_text(), "");
        let alt_snap = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(read_flags(&alt_snap) & MODE_HAS_SELECTION, 0);

        // Selecting inside alt screen and exiting alt screen clears alt selection too.
        vt.set_viewport_selection(0, 0, 0, 7);
        assert_eq!(vt.extract_selection_text(), "ALT_TEXT");
        vt.advance(b"\x1b[?1049l");
        assert_eq!(vt.extract_selection_text(), "");
        let back_snap = vt.encode_viewport_snapshot(0).unwrap();
        assert_eq!(read_flags(&back_snap) & MODE_HAS_SELECTION, 0);
    }

    #[test]
    fn extend_viewport_selection_preserves_anchor_across_scroll_and_word_line_modes() {
        let vt = HeadlessTerminal::new(32, 6, TerminalAppearance::from_theme("orbit-vivid"), None);
        for i in 0..20 {
            vt.advance(format!("row_{i:02}\r\n").as_bytes());
        }
        // Viewport bottom shows row_15..row_19 on rows 0..4 (row 5 is empty prompt line).
        // Start drag at end of row_19 (col 5) so anchor is at (4, 5), then scroll up 5 lines
        // and extend upward to viewport row 2 (row_12, col 0).
        vt.set_viewport_selection(4, 5, 4, 0);
        assert_eq!(vt.extract_selection_text(), "row_19");

        vt.scroll(5);
        let (has_sel, gen) = vt.extend_viewport_selection(2, 0);
        assert!(has_sel);
        assert!(gen.is_some());
        let cross_screen = vt.extract_selection_text();
        assert!(cross_screen.starts_with("row_12\n"), "got: {cross_screen:?}");
        assert!(cross_screen.ends_with("row_19"), "got: {cross_screen:?}");

        // Word-mode drag extension from middle word right and left.
        vt.clear();
        vt.advance(b"alpha beta gamma\r\nsecond line\r\nthird line");
        assert!(vt.select_word_at(0, 7).is_some());
        assert_eq!(vt.extract_selection_text(), "beta");
        assert!(vt.extend_viewport_selection(0, 12).0);
        assert_eq!(vt.extract_selection_text(), "beta gamma");
        assert!(vt.extend_viewport_selection(0, 1).0);
        assert_eq!(vt.extract_selection_text(), "alpha beta");

        // Line-mode drag extension across multiple lines.
        vt.select_line_at(0);
        assert_eq!(vt.extract_selection_text(), "alpha beta gamma");
        assert!(vt.extend_viewport_selection(2, 0).0);
        assert_eq!(
            vt.extract_selection_text(),
            "alpha beta gamma\nsecond line\nthird line"
        );
    }

    #[test]
    fn select_word_ignores_blank_space_and_select_line_handles_long_wrapped_lines() {
        let vt = HeadlessTerminal::new(10, 8, TerminalAppearance::from_theme("orbit-vivid"), None);
        vt.advance(b"hi        \r\n");

        // Double-clicking trailing blank space returns None and leaves no active selection.
        assert!(vt.select_word_at(0, 6).is_none());
        assert_eq!(vt.extract_selection_text(), "");
        let snap = vt.encode_viewport_snapshot(0).unwrap();
        let mode_flags = u16::from_le_bytes(snap[26..28].try_into().unwrap());
        assert_eq!(mode_flags & MODE_HAS_SELECTION, 0);

        // Long wrapped line spanning 45 rows (> old 32-row cap) is selected intact.
        vt.clear();
        let payload = "A".repeat(450);
        vt.advance(payload.as_bytes());
        vt.select_line_at(7);
        assert_eq!(vt.extract_selection_text(), payload);
    }
}
