//! Session-local notifications. Neither endpoint keeps the other alive.
use crate::{Event, EventHandler};
use std::sync::{Arc, Mutex, Weak};

type Slot = Mutex<Option<EventHandler<'static>>>;

/// Keep this guard while observing a session. Drop it to unsubscribe.
#[must_use = "dropping the guard immediately removes the listener"]
pub struct Subscription(Weak<Slot>);

impl Drop for Subscription {
    fn drop(&mut self) {
        let slot = self.0.upgrade();
        // Mark the guard gone before racing an in-flight handler's return.
        self.0 = Weak::new();
        if let Some(slot) = slot {
            let handler = slot
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            drop(handler);
        }
    }
}

#[derive(Default)]
pub(crate) struct Listeners(Vec<Arc<Slot>>);

impl Listeners {
    pub(crate) fn add(&mut self, handler: EventHandler<'static>) -> Subscription {
        self.0.retain(|slot| Arc::weak_count(slot) != 0);
        let slot = Arc::new(Mutex::new(Some(handler)));
        let guard = Subscription(Arc::downgrade(&slot));
        self.0.push(slot);
        guard
    }

    pub(crate) fn emit(&mut self, event: &Event) {
        self.0.retain(|slot| {
            // Never hold a lock across user code: a listener can drop its own guard.
            let lock = || {
                slot.lock()
                    .unwrap_or_else(std::sync::PoisonError::into_inner)
            };
            let Some(mut handler) = lock().take() else {
                return false;
            };
            handler(event);
            let mut current = lock();
            if Arc::weak_count(slot) == 0 {
                return false;
            }
            *current = Some(handler);
            true
        });
    }
}
