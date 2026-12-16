//! Session-local notifications. Neither endpoint keeps the other alive.
use crate::{Call, Event, EventHandler, Output};
use std::sync::{Arc, Mutex, Weak};

/// Select the effects a session listener observes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum EventKind {
    /// Every effect, including calls before dispatch.
    All,
    /// Audio output.
    Audio,
    /// Image output.
    Image,
    /// A `console` line.
    Log,
    /// One-way message from `cell.emit`.
    Message,
    /// Text from `notify`.
    Notice,
    /// Storage write.
    Store,
    /// Text output.
    Text,
    /// Timer request.
    Timer,
    /// Timer cancellation.
    TimerCleared,
    /// Tool request.
    Tool,
    /// Explicit yield.
    Yield,
}

impl From<&Event> for EventKind {
    fn from(event: &Event) -> Self {
        match event {
            Event::Call(Call::Timer { .. }) => Self::Timer,
            Event::Call(Call::Tool { .. } | Call::Clock) => Self::Tool,
            Event::Cleared(_) => Self::TimerCleared,
            Event::Message { .. } => Self::Message,
            Event::Log(_) => Self::Log,
            Event::Notice(_) => Self::Notice,
            Event::Output(Output::Audio { .. }) => Self::Audio,
            Event::Output(Output::Image { .. }) => Self::Image,
            Event::Output(Output::Text(_)) => Self::Text,
            Event::Store { .. } => Self::Store,
            Event::Yield => Self::Yield,
        }
    }
}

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
pub(crate) struct Listeners(Vec<(EventKind, Arc<Slot>)>);

impl Listeners {
    pub(crate) fn add(&mut self, kind: EventKind, handler: EventHandler<'static>) -> Subscription {
        self.0.retain(|(_, slot)| Arc::weak_count(slot) != 0);
        let slot = Arc::new(Mutex::new(Some(handler)));
        let guard = Subscription(Arc::downgrade(&slot));
        self.0.push((kind, slot));
        guard
    }

    pub(crate) fn emit(&mut self, event: &Event) {
        let kind = EventKind::from(event);
        self.0.retain(|(filter, slot)| {
            if *filter != EventKind::All && *filter != kind {
                return Arc::weak_count(slot) != 0;
            }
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
