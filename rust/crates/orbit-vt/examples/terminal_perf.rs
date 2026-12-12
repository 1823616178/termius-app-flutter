use orbit_vt::{themes::TerminalAppearance, HeadlessTerminal, SearchQuery, SnapshotEncodeResult};
use std::hint::black_box;
use std::time::Instant;
fn term(c: u16, r: u16) -> HeadlessTerminal {
    HeadlessTerminal::new(c, r, TerminalAppearance::from_theme("orbit-vivid"), None)
}
fn query(s: &str) -> SearchQuery {
    SearchQuery {
        pattern: s.to_owned(),
        regex: false,
        case_sensitive: true,
        whole_word: false,
    }
}
fn snap(c: u16, r: u16, mode: &str) {
    let vt = term(c, r);
    vt.advance("probe text xyz\r\n".repeat(usize::from(r) * 2).as_bytes());
    if mode == "find" {
        assert!(vt.search(&query("probe"), -1).total > 0);
        vt.scroll_to_bottom();
    }
    if mode == "history" {
        vt.scroll(10).unwrap();
    }
    let len = vt.snapshot_byte_len() + usize::from(r).div_ceil(8) + 12;
    let mut a = vec![0; len];
    let mut b = a.clone();
    let mut gen = 0;
    let mut times = vec![];
    for i in 0..220 {
        if mode == "select" {
            vt.set_viewport_selection(0, 0, 2, 1 + i % 40);
        } else {
            vt.advance(if i % 2 == 0 {
                b"\x1b[4;1HA"
            } else {
                b"\x1b[4;1HB"
            });
        }
        let t = Instant::now();
        let result = vt.try_update_viewport(gen, &a, &mut b);
        let ns = t.elapsed().as_nanos();
        assert_eq!(result, Some(SnapshotEncodeResult::Written(len)));
        if i >= 20 {
            times.push(ns);
        }
        if i % 50 == 0 {
            assert_eq!(
                &b[..vt.snapshot_byte_len()],
                vt.encode_viewport_snapshot(0).unwrap()
            );
        }
        std::mem::swap(&mut a, &mut b);
        gen = vt.generation();
    }
    times.sort_unstable();
    println!(
        "{c}x{r} {mode} snapshot p50 {:.1} p95 {:.1} us",
        times[100] as f64 / 1e3,
        times[190] as f64 / 1e3
    );
}
fn main() {
    for (c, r) in [(200, 60), (400, 120)] {
        for mode in ["normal", "find", "history", "select"] {
            snap(c, r, mode);
        }
    }
    for text in ["a".repeat(190) + "\r\n", "界".repeat(95) + "\r\n"] {
        let vt = term(200, 60);
        vt.set_visible(false);
        let data = text.repeat(10100);
        let t = Instant::now();
        vt.advance(data.as_bytes());
        let parse = t.elapsed();
        let mut find = Vec::new();
        let mut copy = Vec::new();
        for j in 0..7 {
            let t = Instant::now();
            black_box(vt.search(&query(if j % 2 == 0 { "notfound" } else { "nomatch" }), 0));
            find.push(t.elapsed().as_micros());
            vt.select_all();
            let t = Instant::now();
            let s = vt.extract_selection_text();
            copy.push(t.elapsed().as_micros());
            black_box(s);
        }
        println!("cold search {:.2} ms", find[0] as f64 / 1e3);
        find.sort_unstable();
        copy.sort_unstable();
        println!("{} 10k history parse {:.1} MiB/s search miss p50 {:.2} ms select-all extract p50 {:.2} ms",text.chars().next().unwrap(),data.len() as f64/1048576./parse.as_secs_f64(),find[3] as f64/1e3,copy[3] as f64/1e3);
    }
}
