//! Common scheduling for local PTYs and SSH shell channels.
use super::{HeadlessTerminal, PtyReplyCallback};
use parking_lot::Mutex;
use std::sync::{
    atomic::{AtomicBool, AtomicU64, Ordering},
    Arc,
};
use std::time::Duration;
use tokio::{sync::mpsc, time::Instant};
use tokio_util::sync::CancellationToken;

pub fn frame_interval_ns(fps: u16) -> u64 {
    1_000_000_000u64.div_ceil(u64::from(fps.clamp(30, 240)))
}

/// Per-session fixed input window shared by user data and protocol replies.
pub struct InputBudget {
    limit: usize,
    used: usize,
    reset: Instant,
}

impl InputBudget {
    pub fn new(bytes_per_second: usize) -> Self {
        Self {
            limit: bytes_per_second,
            used: 0,
            reset: Instant::now() + Duration::from_secs(1),
        }
    }

    pub async fn acquire(&mut self, bytes: usize, cancel: &CancellationToken) -> bool {
        if self.used + bytes > self.limit && Instant::now() < self.reset {
            tokio::select! {
                _ = cancel.cancelled() => return false,
                _ = tokio::time::sleep_until(self.reset) => {}
            }
        }
        let now = Instant::now();
        if now >= self.reset {
            self.reset = now + Duration::from_secs(1);
            self.used = 0;
        }
        self.used += bytes;
        !cancel.is_cancelled()
    }
}

/// A reader owns its reply sender. EOF releases the writer even if an
/// exited tab keeps the session and its user input sender alive.
pub async fn next_command<T>(
    cancel: &CancellationToken,
    commands: &mut mpsc::Receiver<T>,
    replies: &mut mpsc::Receiver<Vec<u8>>,
    reply: impl FnOnce(Vec<u8>) -> T,
) -> Option<T> {
    tokio::select! {
        _ = cancel.cancelled() => None,
        bytes = replies.recv() => bytes.map(reply),
        cmd = commands.recv() => cmd,
    }
}

#[derive(Default)]
struct Replies {
    pending: AtomicBool,
    bytes: Mutex<Vec<u8>>,
}

pub struct StreamPacer {
    interval: Arc<AtomicU64>,
    frame: Option<Instant>,
    next: Instant,
    sync: Option<Instant>,
    work: Duration,
    bytes: usize,
    replies: Arc<Replies>,
    tx: mpsc::Sender<Vec<u8>>,
}

impl StreamPacer {
    pub fn new(interval: Arc<AtomicU64>) -> (Self, PtyReplyCallback, mpsc::Receiver<Vec<u8>>) {
        // The callback runs under the VT lock. Batch one parse pass, then apply
        // backpressure outside the lock on a separate lane from user input.
        let (tx, rx) = mpsc::channel(8);
        let replies = Arc::new(Replies::default());
        let out = replies.clone();
        let cb = Arc::new(move |s: String| {
            out.bytes.lock().extend_from_slice(s.as_bytes());
            out.pending.store(true, Ordering::Release);
        });
        (
            Self {
                interval,
                frame: None,
                next: Instant::now(),
                sync: None,
                work: Duration::ZERO,
                bytes: 0,
                replies,
                tx,
            },
            cb,
            rx,
        )
    }

    pub fn advance(&mut self, vt: &HeadlessTerminal, bytes: &[u8]) {
        if bytes.is_empty() {
            return;
        }
        let start = Instant::now();
        let outcome = vt.advance_stream(bytes);
        self.work += start.elapsed();
        self.bytes += bytes.len();
        self.sync = outcome.sync_deadline.map(Instant::from_std);
        if outcome.dirty && vt.is_visible() {
            self.frame = Some(self.next);
        }
    }

    pub async fn wait(&self) {
        match self.frame.into_iter().chain(self.sync).min() {
            Some(due) => tokio::time::sleep_until(due).await,
            None => std::future::pending().await,
        }
    }

    pub async fn tick(&mut self, vt: &HeadlessTerminal, cancel: &CancellationToken) -> Option<u64> {
        let now = Instant::now();
        if self.sync.is_some_and(|d| d <= now) {
            self.sync = None;
            if vt.flush_expired_sync().is_some() && vt.is_visible() {
                self.frame = Some(self.next);
            }
        }
        if self.replies.pending.swap(false, Ordering::AcqRel) {
            let bytes = std::mem::take(&mut *self.replies.bytes.lock());
            tokio::select! {
                _ = cancel.cancelled() => return None,
                // A disconnected writer can still have final output to drain.
                _ = self.tx.send(bytes) => {}
            }
        }
        if self.bytes >= 64 * 1024 || self.work >= Duration::from_millis(1) {
            let work = std::mem::take(&mut self.work);
            self.bytes = 0;
            if vt.is_visible() {
                tokio::task::yield_now().await;
            } else {
                let delay = background_delay(Instant::now(), work);
                if delay.is_zero() {
                    tokio::task::yield_now().await;
                } else {
                    tokio::select! {
                        _ = cancel.cancelled() => return None,
                        _ = tokio::time::sleep(delay) => {}
                    }
                }
            }
        }
        let now = Instant::now();
        if self.frame.is_some_and(|d| d <= now) {
            self.frame = None;
            if vt.is_visible() && !cancel.is_cancelled() {
                let interval = Duration::from_nanos(self.interval.load(Ordering::Relaxed));
                self.next += interval;
                if self.next <= now {
                    self.next = now + interval;
                }
                return Some(vt.generation());
            }
        }
        None
    }
}

// Share approximately 2/3 of a core across hidden streams, charging measured
// parsing time. Allow short bursts and bound debt from scheduler stalls.
fn background_delay(now: Instant, work: Duration) -> Duration {
    static FINISH: Mutex<Option<Instant>> = Mutex::new(None);
    let mut finish = FINISH.lock();
    let burst = Duration::from_millis(6);
    let start = finish.unwrap_or(now).max(now - burst);
    let until = (start + work.min(burst).mul_f32(1.5)).min(now + Duration::from_millis(32));
    *finish = Some(until);
    let debt = until.saturating_duration_since(now);
    if debt < Duration::from_millis(2) {
        Duration::ZERO
    } else {
        debt
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn real_dsr_bypasses_full_user_queue_and_eof_releases_writer() {
        let (mut pacer, callback, mut replies) =
            StreamPacer::new(Arc::new(AtomicU64::new(frame_interval_ns(60))));
        let vt = HeadlessTerminal::new(
            80,
            24,
            crate::themes::TerminalAppearance::from_theme("orbit-vivid"),
            Some(callback),
        );
        let cancel = CancellationToken::new();
        let (tx, mut commands) = mpsc::channel(1);
        tx.try_send(b"user".to_vec()).unwrap();
        pacer.advance(&vt, b"\x1b[6n\x1b[6n");
        assert!(pacer.tick(&vt, &cancel).await.is_some());
        assert_eq!(replies.try_recv().unwrap(), b"\x1b[1;1R\x1b[1;1R");
        assert_eq!(commands.try_recv().unwrap(), b"user");
        drop(pacer);
        assert_eq!(
            next_command(&cancel, &mut commands, &mut replies, |x| x).await,
            None
        );
    }

    #[tokio::test]
    async fn replies_survive_backpressure_and_cancel() {
        let (mut pacer, reply, mut rx) =
            StreamPacer::new(Arc::new(AtomicU64::new(frame_interval_ns(60))));
        let vt = HeadlessTerminal::new(
            80,
            24,
            crate::themes::TerminalAppearance::from_theme("orbit-vivid"),
            None,
        );
        let cancel = CancellationToken::new();
        for i in 0..8 {
            reply(i.to_string());
            reply("!".into());
            pacer.tick(&vt, &cancel).await;
        }
        reply("last".into());
        let (frame, first) = tokio::join!(pacer.tick(&vt, &cancel), rx.recv());
        assert!(frame.is_none());
        assert_eq!(first.unwrap(), b"0!");
        for i in 1..8 {
            assert_eq!(rx.recv().await.unwrap(), format!("{i}!").as_bytes());
        }
        assert_eq!(rx.recv().await.unwrap(), b"last");
        for _ in 0..8 {
            reply("fill".into());
            pacer.tick(&vt, &cancel).await;
        }
        reply("cancel".into());
        cancel.cancel();
        assert!(pacer.tick(&vt, &cancel).await.is_none());
    }
}
