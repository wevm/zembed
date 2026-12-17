//! Poll a future to completion on the test thread, as the integration test crates share it.
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
    thread,
    time::{Duration, Instant},
};

// Require a wake for progress, including the timer path, without an executor dependency.
struct Parker(thread::Thread);
impl Wake for Parker {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

/// Poll `future` until it completes, failing after ten seconds without progress.
pub(crate) fn wait<F: Future + Send>(future: F) -> F::Output {
    future.block()
}

/// Poll a future to completion in place, so a synchronous test reads a file call in line.
pub(crate) trait Block: Future + Send + Sized {
    /// Poll `self` until it completes, failing after ten seconds without progress.
    fn block(self) -> Self::Output {
        let mut future = pin!(self);
        let waker = Waker::from(Arc::new(Parker(thread::current())));
        let until = Instant::now() + Duration::from_secs(10);
        loop {
            if let Poll::Ready(output) = future.as_mut().poll(&mut Context::from_waker(&waker)) {
                return output;
            }
            assert!(Instant::now() < until);
            thread::park_timeout(until.saturating_duration_since(Instant::now()));
        }
    }
}

impl<F: Future + Send> Block for F {}
