mod search;
pub mod themes;

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;

use alacritty_terminal::event::{Event as TermEvent, EventListener};
use alacritty_terminal::grid::{Dimensions, Scroll};
use alacritty_terminal::index::{Column, Line, Point};
use alacritty_terminal::term::cell::Flags as CellFlags;
use alacritty_terminal::term::{Config as TermConfig, Term, TermDamage, TermMode};
use alacritty_terminal::vte::ansi::{Color, CursorShape, NamedColor, Processor};
use parking_lot::Mutex;
use serde::{Deserialize, Serialize};

use crate::themes::{dim_argb, ContrastCache, indexed_color_to_argb, TerminalAppearance, TerminalPalette};

pub const SNAPSHOT_HEADER_BYTES: usize = 32;
pub const SNAPSHOT_CELL_BYTES: usize = 16;

pub const MODE_ALT_SCREEN: u16 = 1 << 0;
pub const MODE_BRACKETED_PASTE: u16 = 1 << 1;
pub const MODE_APP_CURSOR: u16 = 1 << 2;
pub const MODE_MOUSE_REPORT: u16 = 1 << 3;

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

    fn contains(&self, line: i32, col: usize) -> bool {
        let (a, b) = self.ordered();
        (line, col) >= (a.line, a.col) && (line, col) <= (b.line, b.col)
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

#[derive(Clone)]
struct OrbitEventProxy {
    pty_reply: Option<PtyReplyCallback>,
}

impl EventListener for OrbitEventProxy {
    fn send_event(&self, event: TermEvent) {
        if let TermEvent::PtyWrite(reply) = event {
            if let Some(cb) = &self.pty_reply {
                cb(reply);
            }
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
        for &b in bytes {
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

struct InnerState {
    term: Term<OrbitEventProxy>,
    processor: Processor,
    osc7: Osc7Tracker,
    palette: TerminalPalette,
    min_contrast: f32,
    selection: Option<SelectionSpan>,
    content_revision: u64,
    layout_revision: u64,
    search_rows: Option<search::RowOrigins>,
    damage_base: u64,
    damaged_rows: Vec<usize>,
    search_request: u64,
    cached_query: Option<SearchQuery>,
    search_matches: Vec<SearchMatch>,
    active_search: Option<usize>,
}

/// Thread-safe headless terminal state machine decoupled from Flutter UI.
/// Always processes SSH output in Rust regardless of window visibility so
/// background sessions never stall or flood the screen upon restore.
pub struct HeadlessTerminal {
    inner: Mutex<InnerState>,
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
        let size = TermSize {
            cols: usize::from(cols.max(2)),
            rows: usize::from(rows.max(1)),
        };
        let mut config = TermConfig::default();
        config.scrolling_history = 10_000;
        let term = Term::new(config, &size, OrbitEventProxy { pty_reply });
        Self {
            inner: Mutex::new(InnerState {
                term,
                processor: Processor::new(),
                osc7: Osc7Tracker::default(),
                palette: appearance.palette,
                min_contrast: appearance.minimum_contrast,
                selection: None,
                content_revision: 0,
                layout_revision: 0,
                search_rows: None,
                damage_base: 0,
                damaged_rows: Vec::new(),
                search_request: 0,
                cached_query: None,
                search_matches: Vec::new(),
                active_search: None,
            }),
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
        const SLICE_BYTES: usize = 16 * 1024;
        const BSU_ESCAPE: &[u8] = b"\x1b[?2026h";

        let mut any_dirty = false;
        let mut sync_deadline = None;

        for (idx, chunk) in bytes.chunks(SLICE_BYTES).enumerate() {
            if idx > 0 && self.snapshot_waiting.load(Ordering::Acquire) {
                std::thread::yield_now();
            }
            let mut state = self.inner.lock();
            let was_syncing = state.processor.sync_timeout().sync_timeout().is_some();
            let synced_before = state.processor.sync_bytes_count();
            let alternate = state.term.mode().contains(TermMode::ALT_SCREEN);

            let InnerState {
                ref mut term,
                ref mut processor,
                ref mut osc7,
                ..
            } = *state;
            osc7.advance(chunk);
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
                state.content_revision = state.content_revision.wrapping_add(1);
                state.cached_query = None;
                any_dirty = true;
            }
            sync_deadline = deadline;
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
        let mut state = self.inner.lock();
        let deadline = state.processor.sync_timeout().sync_timeout()?;
        if std::time::Instant::now() < deadline {
            return None;
        }
        let alternate = state.term.mode().contains(TermMode::ALT_SCREEN);
        let InnerState {
            ref mut term,
            ref mut processor,
            ..
        } = *state;
        processor.stop_sync(term);
        if alternate != state.term.mode().contains(TermMode::ALT_SCREEN) {
            state.invalidate_search();
        }
        state.content_revision = state.content_revision.wrapping_add(1);
        state.cached_query = None;
        Some(self.generation.fetch_add(1, Ordering::AcqRel) + 1)
    }

    pub fn resize(&self, cols: u16, rows: u16) -> u64 {
        let size = TermSize {
            cols: usize::from(cols.max(2)),
            rows: usize::from(rows.max(1)),
        };
        let mut state = self.inner.lock();
        state.term.resize(size);
        state.invalidate_search();
        state.selection = None;
        state.damage_base = 0;
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn scroll(&self, delta_lines: i32) -> u64 {
        let mut state = self.inner.lock();
        state.term.scroll_display(Scroll::Delta(delta_lines));
        state.damage_base = 0;
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn scroll_to_bottom(&self) -> u64 {
        let mut state = self.inner.lock();
        state.term.scroll_display(Scroll::Bottom);
        state.damage_base = 0;
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn clear(&self) -> u64 {
        let mut state = self.inner.lock();
        let InnerState {
            ref mut term,
            ref mut processor,
            ..
        } = *state;
        // ED 2 can move the visible screen into history. Erase history afterwards.
        processor.advance(term, b"\x1b[2J\x1b[3J\x1b[H");
        state.selection = None;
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
        let cols = state.term.columns().saturating_sub(1);
        state.damage_base = 0;
        state.selection = Some(SelectionSpan {
            start: CellCoord {
                line: start_row - offset,
                col: start_col.min(cols),
            },
            end: CellCoord {
                line: end_row - offset,
                col: end_col.min(cols),
            },
        });
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn clear_selection(&self) -> Option<u64> {
        let mut state = self.inner.lock();
        state.selection.take()?;
        state.damage_base = 0;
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
        state.damage_base = 0;
        state.selection = Some(SelectionSpan {
            start: CellCoord { line: top, col: 0 },
            end: CellCoord {
                line: bottom,
                col: last_col,
            },
        });
        self.generation.fetch_add(1, Ordering::AcqRel) + 1
    }

    pub fn extract_selection_text(&self) -> String {
        let state = self.inner.lock();
        let Some(span) = state.selection else {
            return String::new();
        };
        let (start, end) = span.ordered();
        let grid = state.term.grid();
        let cols = state.term.columns();
        let top = state.term.topmost_line().0;
        let bottom = state.term.bottommost_line().0;
        let mut out = String::new();

        for line_idx in start.line.max(top)..=end.line.min(bottom) {
            let row = &grid[Line(line_idx)];
            let c_start = if line_idx == start.line { start.col } else { 0 };
            let c_end = if line_idx == end.line {
                end.col.min(cols.saturating_sub(1))
            } else {
                cols.saturating_sub(1)
            };
            let mut line_str = String::new();
            for col in c_start..=c_end {
                let cell = &row[Column(col)];
                if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER)
                    || cell.flags.contains(CellFlags::LEADING_WIDE_CHAR_SPACER)
                {
                    continue;
                }
                line_str.push(cell.c);
                if let Some(zw) = cell.zerowidth() {
                    for &ch in zw {
                        line_str.push(ch);
                    }
                }
            }
            let wrapped = row[Column(cols.saturating_sub(1))]
                .flags
                .contains(CellFlags::WRAPLINE);
            if line_idx < end.line.min(bottom) {
                if wrapped {
                    out.push_str(&line_str);
                } else {
                    out.push_str(line_str.trim_end());
                    out.push('\n');
                }
            } else {
                out.push_str(line_str.trim_end());
            }
        }
        out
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
    /// The 12-byte trailer records base generation and changed rows [first, end).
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
        let trailer = SNAPSHOT_HEADER_BYTES + rows * stride;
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
            && state.search_matches.is_empty()
            && state.term.grid().display_offset() == 0;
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
        if partial {
            // Bring this inactive slot up to the previous generation before applying damage.
            let mut repair = 0..rows;
            if previous[trailer..trailer + 8] == out[..8] {
                let first_row = &previous[trailer + 8..trailer + 10];
                let start = u16::from_le_bytes(first_row.try_into().unwrap()) as usize;
                let end_row = &previous[trailer + 10..needed];
                let stop = u16::from_le_bytes(end_row.try_into().unwrap()) as usize;
                if start <= stop && stop <= rows {
                    repair = start..stop;
                }
            }
            let bytes = (SNAPSHOT_HEADER_BYTES + repair.start * stride)
                ..(SNAPSHOT_HEADER_BYTES + repair.end * stride);
            out[bytes.clone()].copy_from_slice(&previous[bytes]);
            for &row in &dirty {
                Self::encode_rows(&state, row..row + 1, out);
                let start = SNAPSHOT_HEADER_BYTES + row * stride;
                if out[start..start + stride] != previous[start..start + stride] {
                    first = first.min(row);
                    end = row + 1;
                }
            }
            if end == 0 {
                first = 0;
            }
        } else {
            Self::encode_rows(&state, 0..rows, out);
            first = 0;
            end = rows;
        }
        Self::encode_header(&state, generation, out);
        let base = if partial { last_generation } else { 0 };
        out[trailer..trailer + 8].copy_from_slice(&base.to_le_bytes());
        out[trailer + 8..trailer + 10].copy_from_slice(&(first as u16).to_le_bytes());
        out[trailer + 10..needed].copy_from_slice(&(end as u16).to_le_bytes());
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

            let mut next_match = row_match_start;
            for col in 0..cols {
                let cell = &row[Column(col)];
                let mut fg = resolve_color(cell.fg, palette, true);
                let mut bg = resolve_color(cell.bg, palette, false);

                if cell.flags.contains(CellFlags::DIM) {
                    fg = dim_argb(fg);
                }
                if cell.flags.contains(CellFlags::INVERSE) {
                    std::mem::swap(&mut fg, &mut bg);
                }
                if cell.flags.contains(CellFlags::HIDDEN) {
                    fg = bg;
                }

                let mut flags: u16 = 0;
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

                if state.selection.is_some_and(|s| s.contains(line_idx, col)) {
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

                fg = contrast.adjust(fg, bg);

                let cell_out = &mut out[offset..offset + SNAPSHOT_CELL_BYTES];
                cell_out[0..4].copy_from_slice(&(cell.c as u32).to_le_bytes());
                cell_out[4..8].copy_from_slice(&fg.to_le_bytes());
                cell_out[8..12].copy_from_slice(&bg.to_le_bytes());
                cell_out[12..14].copy_from_slice(&flags.to_le_bytes());
                cell_out[14..16].copy_from_slice(&0u16.to_le_bytes());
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
            spare.resize(len + 12, 0);
            let base = if force { 0 } else { generation };
            assert_eq!(vt.try_update_viewport(base, &previous, &mut spare[..8]),
                Some(SnapshotEncodeResult::BufferTooSmall { needed: len + 12 }));
            assert_eq!(vt.try_update_viewport(base, &previous, &mut spare),
                Some(SnapshotEncodeResult::Written(len + 12)));
            let reference = vt.encode_viewport_snapshot(0).unwrap();
            assert_eq!(&spare[..len], reference.as_slice());
            let first = u16::from_le_bytes(spare[len + 8..len + 10].try_into().unwrap());
            let end = u16::from_le_bytes(spare[len + 10..len + 12].try_into().unwrap());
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
        assert_eq!(pull(false), (0, 12));
        vt.clear_selection();
        pull(false);
        vt.search(&SearchQuery { pattern: "ab".into(), case_sensitive: true, regex: false, whole_word: false }, 1);
        pull(false);
        vt.advance(&b"abcdefgh\r\n".repeat(20));
        pull(false);
        vt.scroll(5);
        pull(false);
        vt.scroll_to_bottom();
        pull(false);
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
    }

    #[test]
    fn benchmark_truecolor_stream_and_sparse_updates() {
        use std::fmt::Write;
        use std::time::{Duration, Instant};

        let vt = HeadlessTerminal::new(200, 60, TerminalAppearance::from_theme("orbit-vivid"), None);
        let mut previous = vec![0; vt.snapshot_byte_len() + 12];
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
}
