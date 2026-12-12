use super::{CellFlags, HeadlessTerminal, InnerState, Line, SearchMatch, SearchQuery, SearchResult};
use alacritty_terminal::grid::{Dimensions, Row};
use alacritty_terminal::term::cell::Cell;
use regex::{Regex, RegexBuilder};
use std::sync::atomic::Ordering;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::collections::HashMap;
use std::sync::Arc;
use alacritty_terminal::index::Column;

const SEARCH_PAGE_ROWS: usize = 64;

#[derive(Default)]
pub(super) struct SearchLine {
    text: String,
    // ASCII occupies one byte and one cell. Only exceptions need a mapping.
    special: Vec<CellSpan>,
}

#[derive(Clone, Copy, Hash)]
struct CellSpan {
    byte_start: usize,
    byte_end: usize,
    col: usize,
    width: usize,
    // Consecutive wide glyphs of equal byte/cell width form one span.
    stride: usize,
}

impl SearchLine {
    pub(super) fn read(&mut self, row: &Row<Cell>) {
        self.text.clear();
        self.special.clear();
        let padding = append_row(row, &mut self.text, &mut self.special);
        self.pad(padding);
    }

    fn pad(&mut self, mut count: usize) {
        const SPACES: &str = "                                                                ";
        while count >= SPACES.len() {
            self.text.push_str(SPACES);
            count -= SPACES.len();
        }
        self.text.push_str(&SPACES[..count]);
    }

    pub(super) fn signature(&self) -> u64 {
        let mut hash = DefaultHasher::new();
        self.text.hash(&mut hash);
        self.special.hash(&mut hash);
        hash.finish()
    }

    fn column(&self, byte: usize, end: bool) -> usize {
        let i = self.special.partition_point(|span| span.byte_start <= byte);
        if i == 0 {
            return byte;
        }
        let span = &self.special[i - 1];
        let glyph = (byte.min(span.byte_end) - span.byte_start) / span.stride;
        let col = span.col + glyph * span.width;
        if byte < span.byte_end {
            if end { col + span.width - 1 } else { col }
        } else {
            col + (byte - span.byte_end)
        }
    }

    fn collect(&self, re: &Regex, line: i32, matches: &mut Vec<SearchMatch>) {
        let mut signature = None;
        for m in re.find_iter(&self.text).filter(|m| !m.is_empty()) {
            matches.push(SearchMatch {
                line,
                start_col: self.column(m.start(), false) as u16,
                end_col: self.column(m.end() - 1, true) as u16,
                line_signature: *signature.get_or_insert_with(|| self.signature()),
            });
        }
    }
}

// All positions in a span are relative to the start of its row. Omit trailing
// plain spaces from the owned image and restore them before regex matching.
fn append_row(row: &Row<Cell>, text: &mut String, spans: &mut Vec<CellSpan>) -> usize {
    let cells = &row[..];
    let used = cells.iter().rposition(|cell| {
        cell.c != ' ' || cell.flags.intersects(CellFlags::WIDE_CHAR | CellFlags::WIDE_CHAR_SPACER)
            || cell.zerowidth().is_some_and(|marks| !marks.is_empty())
    }).map_or(0, |last| last + 1);
    let base = text.len();
    let mut run_start = None;
    for (col, cell) in cells[..used].iter().enumerate() {
        if cell.flags.contains(CellFlags::WIDE_CHAR_SPACER) {
            continue;
        }
        let start = text.len();
        text.push(cell.c);
        if let Some(marks) = cell.zerowidth() {
            text.extend(marks.iter().copied());
        }
        let width = if cell.flags.contains(CellFlags::WIDE_CHAR) { 2 } else { 1 };
        if text.len() - start != 1 || width != 1 {
            let stride = text.len() - start;
            let byte_start = start - base;
            let byte_end = text.len() - base;
            if let Some((next_col, prev_stride, prev_width)) = run_start {
                if (next_col, prev_stride, prev_width) == (col, stride, width) {
                    spans.last_mut().unwrap().byte_end = byte_end;
                    run_start = Some((col + width, stride, width));
                    continue;
                }
            }
            spans.push(CellSpan { byte_start, byte_end, col, width, stride });
            run_start = Some((col + width, stride, width));
        } else {
            run_start = None;
        }
    }
    cells.len() - used
}

// Alacritty rotates row buffers when the grid scrolls. An address is only a
// lookup hint; the text and cell-layout signature must also match before use.
fn row_key(row: &Row<Cell>) -> usize {
    std::ptr::from_ref(&row[Column(0)]).addr()
}

pub(super) struct RowOrigins(HashMap<usize, i32>);

impl RowOrigins {
    pub(super) fn get(&self, row: &Row<Cell>) -> Option<i32> {
        self.0.get(&row_key(row)).copied()
    }
}

struct CapturedRow {
    key: usize,
    text_end: usize,
    spans_end: usize,
    padding: usize,
    wrapped: bool,
    has_leading_spacer: bool,
}

pub(super) struct SearchImage {
    pub(super) revision: u64,
    layout: u64,
    first: i32,
    text: String,
    spans: Vec<CellSpan>,
    rows: Vec<CapturedRow>,
}

impl SearchImage {
    fn new(state: &InnerState) -> Self {
        let term = &state.term;
        Self {
            revision: state.content_revision,
            layout: state.layout_revision,
            first: term.topmost_line().0,
            text: String::with_capacity((term.total_lines() * term.columns()).min(2 * 1024 * 1024)),
            spans: Vec::new(),
            rows: Vec::with_capacity(term.total_lines()),
        }
    }

    fn append(&mut self, state: &InnerState, count: usize) {
        let term = &state.term;
        let first = self.first + self.rows.len() as i32;
        for line in first..first + count as i32 {
            let row = &term.grid()[Line(line)];
            let padding = append_row(row, &mut self.text, &mut self.spans);
            let last = row[Column(term.columns() - 1)].flags;
            self.rows.push(CapturedRow {
                key: row_key(row),
                text_end: self.text.len(),
                spans_end: self.spans.len(),
                padding,
                wrapped: last.contains(CellFlags::WRAPLINE),
                has_leading_spacer: last.contains(CellFlags::LEADING_WIDE_CHAR_SPACER),
            });
        }
    }

    fn capture(state: &InnerState) -> Self {
        let mut image = Self::new(state);
        image.append(state, state.term.total_lines());
        image
    }

    fn cacheable(&self) -> bool {
        self.text.capacity() + self.rows.capacity() * std::mem::size_of::<CapturedRow>()
            + self.spans.capacity() * std::mem::size_of::<CellSpan>() <= 8 * 1024 * 1024
    }

    // The compact image can also serve full-line copies without touching the grid.
    pub(super) fn copy_lines(&self, start: i32, end: i32) -> Option<String> {
        let mut out = String::with_capacity(self.text.len().min(256 * 1024));
        for line in start..=end {
            let i = usize::try_from(line - self.first).ok()?;
            let row = self.rows.get(i)?;
            if row.has_leading_spacer { return None; }
            let from = if i == 0 { 0 } else { self.rows[i-1].text_end };
            let text = &self.text[from..row.text_end];
            if line < end && row.wrapped {
                out.push_str(text);
                out.extend(std::iter::repeat_n(' ', row.padding));
            } else {
                out.push_str(text.trim_end());
                if line < end { out.push('\n'); }
            }
        }
        Some(out)
    }

    fn scan(&self, regex: &Regex, matches: &mut Vec<SearchMatch>, current: impl Fn() -> bool) -> bool {
        let mut line = SearchLine::default();
        let (mut text_start, mut spans_start) = (0, 0);
        for (i, row) in self.rows.iter().enumerate() {
            if i % SEARCH_PAGE_ROWS == 0 && !current() {
                return false;
            }
            line.text.clear();
            line.text.push_str(&self.text[text_start..row.text_end]);
            line.special.clear();
            line.special.extend_from_slice(&self.spans[spans_start..row.spans_end]);
            line.pad(row.padding);
            line.collect(regex, self.first + i as i32, matches);
            text_start = row.text_end;
            spans_start = row.spans_end;
        }
        true
    }

    fn origins(&self) -> RowOrigins {
        RowOrigins(self.rows.iter().enumerate().map(|(i, row)| (row.key, self.first + i as i32)).collect())
    }
}

impl InnerState {
    fn damage_highlights(&mut self, active_only: bool) {
        if self.search_matches.is_empty() || self.damage_base == 0 { return; }
        let offset = self.term.grid().display_offset() as i32;
        self.search_damage.resize(self.term.screen_lines(), false);
        for row in 0..self.term.screen_lines() {
            let line = row as i32 - offset;
            let source = match &self.search_rows {
                Some(origins) => origins.get(&self.term.grid()[Line(line)]),
                None => Some(line),
            };
            let Some(source) = source else { continue; };
            let hit = if active_only {
                self.active_search.is_some_and(|i| self.search_matches[i].line == source)
            } else {
                self.search_matches.binary_search_by_key(&source, |m| m.line).is_ok()
            };
            if hit { self.search_damage[row] = true; }
        }
    }

    pub(super) fn invalidate_search(&mut self) {
        self.damage_base = 0;
        self.history = None;
        self.content_revision = self.content_revision.wrapping_add(1);
        self.cached_query = None;
        self.layout_revision = self.layout_revision.wrapping_add(1);
        self.search_rows = None;
        self.search_matches.clear();
        self.active_search = None;
    }

    fn select_from_image(&mut self, image: &SearchImage, origins: &RowOrigins, matches: &[SearchMatch], step: i32) -> SearchResult {
        let total = matches.len();
        let no_selection = SearchResult { total, active_index: -1 };
        if total == 0 {
            return no_selection;
        }
        let mut idx = i64::from(step).rem_euclid(total as i64) as usize;
        let top = self.term.topmost_line().0;
        let bottom = self.term.bottommost_line().0;
        // During append-only scrolling, the oldest rows may already be gone.
        if let Some(first_live) = origins.get(&self.term.grid()[Line(top)]) {
            if matches[idx].line < first_live {
                idx = matches.partition_point(|m| m.line < first_live);
                if idx == total {
                    return no_selection;
                }
            }
        }
        let hit = matches[idx];
        let key = image.rows[(hit.line - image.first) as usize].key;
        let Some(line) = (top..=bottom).find(|&i| row_key(&self.term.grid()[Line(i)]) == key) else {
            return no_selection;
        };
        let mut checked = SearchLine::default();
        checked.read(&self.term.grid()[Line(line)]);
        if checked.signature() != hit.line_signature {
            return no_selection;
        }
        self.scroll_to_line(line);
        SearchResult { total, active_index: idx as i32 }
    }

    fn select_match(&mut self, step: i32) -> SearchResult {
        let total = self.search_matches.len();
        if total == 0 {
            self.active_search = None;
            return SearchResult { total, active_index: -1 };
        }
        let index = i64::from(step).rem_euclid(total as i64) as usize;
        self.active_search = Some(index);
        self.scroll_to_line(self.search_matches[index].line);
        SearchResult { total, active_index: index as i32 }
    }

    fn scroll_to_line(&mut self, line: i32) {
        let offset = if line < 0 { -line + self.term.screen_lines() as i32 / 2 } else { 0 };
        let current = self.term.grid().display_offset() as i32;
        self.term.scroll_display(alacritty_terminal::grid::Scroll::Delta(offset - current));
    }
}

impl HeadlessTerminal {
    pub fn search(&self, query: &SearchQuery, step: i32) -> SearchResult {
        self.search_versioned(query, step, None)
            .unwrap_or(SearchResult { total: 0, active_index: -1 })
    }

    /// A supplied request number is monotonic within one SSH session.
    /// A superseded request never publishes highlights or changes the scroll position.
    pub fn search_versioned(&self, query: &SearchQuery, step: i32, sequence: Option<u64>) -> Option<SearchResult> {
        let mut state = self.inner.lock();
        let request = sequence.unwrap_or(state.search_request + 1);
        if request <= state.search_request {
            return None;
        }
        state.search_request = request;
        if state.cached_query.as_ref() == Some(query) {
            state.damage_highlights(true);
            let result = state.select_match(step);
            state.damage_highlights(true);
            self.generation.fetch_add(1, Ordering::AcqRel);
            return Some(result);
        }
        drop(state);

        let matches = Vec::new();
        if let Some(regex) = compile(query) {
            // Serialize image construction, but let new requests cancel stale work
            // before they wait for the worker. Do not wait for it under the VT lock.
            let _worker = self.search_worker.lock();
            let image = {
                let state = self.inner.lock();
                if state.search_request != request { return None; }
                let cached = state.history.as_ref().filter(|h| h.revision == state.content_revision).cloned();
                drop(state);
                match cached {
                    Some(image) => image,
                    None => self.capture_paged(request)?,
                }
            };
            return self.search_captured(image, &regex, query, request, step, matches);
        }
        let state = self.inner.lock();
        if state.search_request != request {
            return None;
        }
        Some(self.finish_search(state, query, matches, step))
    }

    fn capture_paged(&self, request: u64) -> Option<Arc<SearchImage>> {
        let mut image = SearchImage::new(&self.inner.lock());
        loop {
            let state = self.inner.lock();
            if state.search_request != request { return None; }
            // A streaming writer changed the grid between pages. Take one
            // consistent image rather than mix revisions or retry forever.
            if image.revision != state.content_revision {
                return Some(Arc::new(SearchImage::capture(&state)));
            }
            let remaining = state.term.total_lines() - image.rows.len();
            image.append(&state, remaining.min(SEARCH_PAGE_ROWS));
            if remaining <= SEARCH_PAGE_ROWS { return Some(Arc::new(image)); }
        }
    }

    fn search_captured(
        &self,
        mut image: Arc<SearchImage>,
        regex: &Regex,
        query: &SearchQuery,
        request: u64,
        step: i32,
        mut matches: Vec<SearchMatch>,
    ) -> Option<SearchResult> {
        loop {
            matches.clear();
            // Omitted padding is all ASCII spaces. For exact literals without
            // spaces, a miss on the concatenated image proves a miss on every row.
            let absent = !query.regex && query.case_sensitive && !query.pattern.contains(' ')
                && memchr::memmem::find(image.text.as_bytes(), query.pattern.as_bytes()).is_none();
            if !absent && !image.scan(regex, &mut matches, || self.inner.lock().search_request == request) {
                return None;
            }
            let mut state = self.inner.lock();
            if state.search_request != request {
                return None;
            }
            if state.layout_revision != image.layout {
                drop(state);
                image = self.capture_paged(request)?;
                continue;
            }
            if state.content_revision == image.revision {
                if image.cacheable() { state.history = Some(image); }
                return Some(self.finish_search(state, query, matches, step));
            }
            drop(state);
            let origins = image.origins();
            let mut state = self.inner.lock();
            if state.search_request != request { return None; }
            if state.layout_revision != image.layout {
                drop(state);
                image = self.capture_paged(request)?;
                continue;
            }
            state.damage_highlights(false);
            // The count is from one coherent image. Only a verified live row may receive focus.
            let result = state.select_from_image(&image, &origins, &matches, step);
            state.search_matches = matches;
            state.active_search = usize::try_from(result.active_index).ok();
            state.search_rows = Some(origins);
            state.cached_query = None;
            state.damage_highlights(false);
            self.generation.fetch_add(1, Ordering::AcqRel);
            return Some(result);
        }
    }

    fn finish_search(&self, mut state: parking_lot::MutexGuard<'_, InnerState>, query: &SearchQuery, matches: Vec<SearchMatch>, step: i32) -> SearchResult {
        state.damage_highlights(false);
        state.search_rows = None;
        state.cached_query = Some(query.clone());
        state.search_matches = matches;
        let result = state.select_match(step);
        state.damage_highlights(false);
        self.generation.fetch_add(1, Ordering::AcqRel);
        result
    }
}

fn compile(query: &SearchQuery) -> Option<Regex> {
    if query.pattern.is_empty() {
        return None;
    }
    let mut pattern = if query.regex { query.pattern.clone() } else { regex::escape(&query.pattern) };
    if query.whole_word {
        pattern = format!(r"\b(?:{pattern})\b");
    }
    RegexBuilder::new(&pattern).case_insensitive(!query.case_sensitive).build().ok()
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{themes::TerminalAppearance, FLAG_SEARCH_MATCH, FLAG_SEARCH_ACTIVE, SNAPSHOT_CELL_BYTES, SNAPSHOT_HEADER_BYTES};

    fn terminal() -> HeadlessTerminal {
        HeadlessTerminal::new(20, 4, TerminalAppearance::from_theme("orbit-vivid"), None)
    }

    fn literal(pattern: &str) -> SearchQuery {
        SearchQuery { pattern: pattern.into(), case_sensitive: true, regex: false, whole_word: false }
    }

    fn flags(frame: &[u8], index: usize) -> u16 {
        let pos = SNAPSHOT_HEADER_BYTES + index * SNAPSHOT_CELL_BYTES + 12;
        u16::from_le_bytes(frame[pos..pos+2].try_into().unwrap())
    }

    #[test]
    fn paged_copy_matches_cached_text_and_invalidates_after_output() {
        for data in ["ASCII  spaces \r\n", "中文漢字e\u{301}   \r\n", "abc   xyz  abc     界\r\n", "wrapped line        more\r\n"] {
            let vt = terminal();
            vt.advance(data.repeat(150).as_bytes());
            vt.select_all();
            let cold = vt.extract_selection_text();
            vt.search(&literal("missing"), 0);
            assert!(vt.inner.lock().history.is_some());
            assert_eq!(vt.extract_selection_text(), cold);
            vt.advance(b"latest");
            assert!(vt.inner.lock().history.is_none());
            vt.select_all();
            assert!(vt.extract_selection_text().contains("latest"));
            vt.clear();
            assert!(vt.inner.lock().history.is_none());
        }
    }

    #[test]
    fn adjacent_wide_runs_keep_byte_to_cell_mapping() {
        let vt = terminal();
        vt.advance("漢字界xyz日本語".as_bytes());
        assert_eq!(vt.search(&literal("字界xyz日"), 0).total, 1);
        let m = vt.inner.lock().search_matches[0];
        assert_eq!((m.start_col, m.end_col), (2, 10));
    }

    fn capture_request(vt: &HeadlessTerminal) -> (u64, Arc<SearchImage>) {
        let mut state = vt.inner.lock();
        state.search_request += 1;
        (state.search_request, Arc::new(SearchImage::capture(&state)))
    }

    #[test]
    fn captured_matches_follow_scrolled_rows_and_preserve_trailing_space_semantics() {
        let vt = terminal();
        vt.advance("start\r\n你e\u{301} target\r\nend\r\n".as_bytes());
        let q = SearchQuery { pattern: "target +$".into(), regex: true, ..literal("") };
        let (seq, image) = capture_request(&vt);
        vt.advance(b"one\r\ntwo\r\nthree\r\nfour\r\n");
        let result = vt.search_captured(image, &compile(&q).unwrap(), &q, seq, 0, Vec::new()).unwrap();
        assert_eq!((result.total, result.active_index), (1, 0));
        let frame = vt.encode_viewport_snapshot(0).unwrap();
        let text = vt.viewport_text_debug();
        let row = text.lines().position(|s| s.contains("target")).unwrap();
        assert_ne!(flags(&frame, row * 20 + 4) & FLAG_SEARCH_ACTIVE, 0);
        assert_ne!(flags(&frame, row * 20 + 19) & FLAG_SEARCH_ACTIVE, 0);
    }

    #[test]
    fn captured_search_rechecks_clear_and_never_scrolls_to_rewritten_text() {
        let vt = terminal();
        vt.advance(b"target");
        let q = literal("target");
        let regex = compile(&q).unwrap();
        let (seq, image) = capture_request(&vt);
        vt.advance(b"\r------");
        let stale = vt.search_captured(image, &regex, &q, seq, 0, Vec::new()).unwrap();
        assert_eq!((stale.total, stale.active_index), (1, -1));
        assert_eq!(flags(&vt.encode_viewport_snapshot(0).unwrap(), 0) & FLAG_SEARCH_ACTIVE, 0);
        vt.advance(b"\rtarget");
        let (seq, image) = capture_request(&vt);
        vt.clear();
        let result = vt.search_captured(image, &regex, &q, seq, 0, Vec::new()).unwrap();
        assert_eq!((result.total, result.active_index), (0, -1));
    }

    #[test]
    fn an_old_image_cannot_publish_after_a_newer_search() {
        let vt = terminal();
        let (seq, image) = capture_request(&vt);
        let q = literal("superseded");
        vt.search(&literal("current"), 0);
        let generation = vt.generation();
        assert!(vt.search_captured(image, &compile(&q).unwrap(), &q, seq, 0, Vec::new()).is_none());
        assert_eq!(vt.generation(), generation);
    }

    #[test]
    fn display_read_yields_to_a_writer_and_can_pull_the_final_generation() {
        let vt = terminal();
        let mut buf = vec![0; vt.snapshot_byte_len()];
        let held = vt.inner.lock();
        assert_eq!(vt.try_encode_viewport_snapshot_into(0, &mut buf), None);
        drop(held);
        let latest = vt.advance(b"final");
        assert_eq!(vt.try_encode_viewport_snapshot_into(0, &mut buf),
            Some(crate::SnapshotEncodeResult::Written(buf.len())));
        assert_eq!(u64::from_le_bytes(buf[..8].try_into().unwrap()), latest);
        assert_eq!(vt.try_encode_viewport_snapshot_into(latest, &mut buf),
            Some(crate::SnapshotEncodeResult::Unchanged));
    }

    #[test]
    fn navigation_wraps_backwards_and_superseded_requests_do_not_publish() {
        let vt = terminal();
        vt.advance(b"x x x");
        let q = literal("x");
        assert_eq!(vt.search_versioned(&q, -1, Some(4)).unwrap().active_index, 2);
        let generation = vt.generation();
        assert!(vt.search_versioned(&literal(""), 0, Some(3)).is_none());
        assert_eq!(vt.generation(), generation);
        assert_eq!(vt.search(&q, i32::MIN).active_index, 1);
        vt.advance(b" x");
        assert_eq!(vt.search(&q, -1).total, 4);
        vt.clear();
        assert_eq!(vt.search(&q, 0).total, 0);
    }

    #[test]
    fn combining_and_wide_cells_highlight_their_grid_columns() {
        let vt = terminal();
        vt.advance("你Ae\u{301}界x".as_bytes());
        let q = literal("e\u{301}界");
        assert_eq!(vt.search(&q, 0).total, 1);
        let frame = vt.encode_viewport_snapshot(0).unwrap();
        for col in 0..7 {
            assert_eq!(flags(&frame, col) & FLAG_SEARCH_ACTIVE != 0, (3..=5).contains(&col));
        }
        assert_eq!(vt.search(&literal("x"), 0).total, 1);
        let frame = vt.encode_viewport_snapshot(0).unwrap();
        assert_ne!(flags(&frame, 6) & FLAG_SEARCH_ACTIVE, 0);
    }

    #[test]
    fn output_retains_unchanged_row_highlights_and_rejects_stale_columns() {
        let vt = terminal();
        vt.advance(b"needle\r\nneedle");
        assert_eq!(vt.search(&literal("needle"), 0).total, 2);
        vt.advance(b"\r------");
        let frame = vt.encode_viewport_snapshot(0).unwrap();
        assert_ne!(flags(&frame, 0) & FLAG_SEARCH_ACTIVE, 0);
        assert_eq!(flags(&frame, 20) & (FLAG_SEARCH_ACTIVE | FLAG_SEARCH_MATCH), 0);
        assert_eq!(vt.search(&literal("needle"), 0).total, 1);
    }
}
