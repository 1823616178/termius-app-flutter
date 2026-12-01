use parking_lot::Mutex;
use tokio::sync::{Mutex as AsyncMutex, Notify};

pub const MAX_CONCURRENT_FILES: usize = 16;

struct Capacity {
    limit: usize,
    running: usize,
}

pub(super) struct TransferSlots {
    capacity: Mutex<Capacity>,
    admission: AsyncMutex<()>,
    changed: Notify,
}

impl TransferSlots {
    pub(super) fn new(limit: usize) -> Self {
        Self {
            capacity: Mutex::new(Capacity {
                limit: limit.clamp(1, MAX_CONCURRENT_FILES),
                running: 0,
            }),
            admission: AsyncMutex::new(()),
            changed: Notify::new(),
        }
    }

    pub(super) fn set_limit(&self, limit: usize) {
        self.capacity.lock().limit = limit.clamp(1, MAX_CONCURRENT_FILES);
        self.changed.notify_one();
    }

    pub(super) async fn acquire(&self) -> TransferSlot<'_> {
        // Only the head of the FIFO admission queue waits for a capacity change.
        // notify_one remembers a release between checking capacity and awaiting it.
        let _turn = self.admission.lock().await;
        loop {
            {
                let mut capacity = self.capacity.lock();
                if capacity.running < capacity.limit {
                    capacity.running += 1;
                    return TransferSlot(self);
                }
            }
            self.changed.notified().await;
        }
    }
}

pub(super) struct TransferSlot<'a>(&'a TransferSlots);

impl Drop for TransferSlot<'_> {
    fn drop(&mut self) {
        self.0.capacity.lock().running -= 1;
        self.0.changed.notify_one();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn lowering_limit_waits_for_running_transfers_to_drain() {
        let slots = TransferSlots::new(2);
        let first = slots.acquire().await;
        let second = slots.acquire().await;
        slots.set_limit(1);
        drop(first);
        let waiting = slots.acquire();
        tokio::pin!(waiting);
        tokio::select! {
            biased;
            _ = &mut waiting => panic!("a running transfer still occupies the only slot"),
            _ = tokio::task::yield_now() => {}
        }
        drop(second);
        let _next = waiting.await;
    }
}
