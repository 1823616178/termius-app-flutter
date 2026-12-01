use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use parking_lot::Mutex;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

use crate::SftpError;

const MIN_BUCKET_CAPACITY: f64 = 64.0 * 1024.0;
const MAX_BUCKET_CAPACITY: f64 = 512.0 * 1024.0;

/// Token-bucket async rate limiter supporting instant live reconfiguration and cancellation.
pub struct AsyncRateLimiter {
    bytes_per_sec: AtomicU64,
    state: Mutex<(f64, Instant)>,
    changed: Notify,
}

impl AsyncRateLimiter {
    pub fn new(bytes_per_sec: u64) -> Self {
        let cap = bucket_capacity(bytes_per_sec);
        Self {
            bytes_per_sec: AtomicU64::new(bytes_per_sec),
            state: Mutex::new((cap, Instant::now())),
            changed: Notify::new(),
        }
    }

    pub fn set_limit_bps(&self, bytes_per_sec: u64) {
        self.bytes_per_sec.store(bytes_per_sec, Ordering::Release);
        self.changed.notify_waiters();
    }

    pub fn limit_bps(&self) -> u64 {
        self.bytes_per_sec.load(Ordering::Acquire)
    }

    pub async fn consume(&self, bytes: usize, cancel: &CancellationToken) -> Result<(), SftpError> {
        if bytes == 0 {
            return Ok(());
        }
        if cancel.is_cancelled() {
            return Err(SftpError::Cancelled);
        }
        let initial_rate = self.bytes_per_sec.load(Ordering::Acquire);
        if initial_rate == 0 {
            return Ok(());
        }

        let mut remaining = bytes as f64;
        while remaining > 0.0 {
            if cancel.is_cancelled() {
                return Err(SftpError::Cancelled);
            }
            // Register before reading the rate so a concurrent change wakes this wait.
            let notified = self.changed.notified();
            let wait_ms = {
                let rate = self.bytes_per_sec.load(Ordering::Acquire);
                let mut guard = self.state.lock();
                if rate == 0 {
                    guard.1 = Instant::now();
                    return Ok(());
                }
                let capacity = bucket_capacity(rate);
                let now = Instant::now();
                let elapsed = now.duration_since(guard.1).as_secs_f64();
                guard.1 = now;
                guard.0 = (guard.0 + elapsed * (rate as f64)).min(capacity);

                if guard.0 >= remaining {
                    guard.0 -= remaining;
                    return Ok(());
                }
                if guard.0 > 0.0 {
                    remaining -= guard.0;
                    guard.0 = 0.0;
                }
                let wait_secs = remaining.min(capacity) / (rate as f64);
                (wait_secs * 1000.0).ceil().max(8.0) as u64
            };
            tokio::select! {
                _ = cancel.cancelled() => return Err(SftpError::Cancelled),
                _ = notified => {}
                _ = tokio::time::sleep(Duration::from_millis(wait_ms)) => {}
            }
        }
        Ok(())
    }
}

fn bucket_capacity(bytes_per_sec: u64) -> f64 {
    if bytes_per_sec == 0 {
        0.0
    } else {
        (bytes_per_sec as f64).clamp(MIN_BUCKET_CAPACITY, MAX_BUCKET_CAPACITY)
    }
}

/// Sliding-window (2.0s) + Exponential Moving Average transfer speed & ETA estimator.
pub struct SpeedEstimator {
    samples: VecDeque<(Instant, u64)>,
    ema_bps: f64,
    started_at: Instant,
    initial_offset: u64,
}

impl SpeedEstimator {
    pub fn new(initial_offset: u64) -> Self {
        let now = Instant::now();
        let mut samples = VecDeque::with_capacity(32);
        samples.push_back((now, initial_offset));
        Self {
            samples,
            ema_bps: 0.0,
            started_at: now,
            initial_offset,
        }
    }

    pub fn sample(&mut self, transferred_bytes: u64, total_bytes: u64) -> (u64, Option<u64>) {
        let now = Instant::now();
        self.samples.push_back((now, transferred_bytes));
        let window_cutoff = now.checked_sub(Duration::from_millis(2000)).unwrap_or(self.started_at);
        while self.samples.len() > 2 {
            if let Some(&(ts, _)) = self.samples.get(1) {
                if ts <= window_cutoff {
                    self.samples.pop_front();
                    continue;
                }
            }
            break;
        }

        let &(oldest_ts, oldest_bytes) = self.samples.front().unwrap();
        let dt = now.duration_since(oldest_ts).as_secs_f64();
        let delta_bytes = transferred_bytes.saturating_sub(oldest_bytes);
        let instant_bps = if dt >= 0.04 {
            delta_bytes as f64 / dt
        } else {
            let total_dt = now.duration_since(self.started_at).as_secs_f64();
            let net = transferred_bytes.saturating_sub(self.initial_offset);
            if total_dt <= 0.001 {
                net as f64
            } else {
                net as f64 / total_dt
            }
        };

        if self.ema_bps <= 1.0 {
            self.ema_bps = instant_bps;
        } else {
            self.ema_bps = 0.42 * instant_bps + 0.58 * self.ema_bps;
        }
        let speed_bps = self.ema_bps.max(0.0).round() as u64;
        let eta_secs = if speed_bps > 0 && total_bytes > transferred_bytes {
            Some((total_bytes - transferred_bytes).div_ceil(speed_bps))
        } else if total_bytes > 0 && transferred_bytes >= total_bytes {
            Some(0)
        } else {
            None
        };
        (speed_bps, eta_secs)
    }
}
