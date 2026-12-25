//! Supply a deterministic clock and random source for reproducible runs in a web image.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{Clock, Event, Output, Random, Runtime, SpawnOptions, Status, runtime};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // These fixed values suit replay, not cryptographic use.
    let runtime = Runtime::create(runtime::Create {
        clock: Some(Clock {
            wall: Arc::new(|| 1_700_000_000_000.0),
            monotonic: Arc::new(|| 42.0),
        }),
        random: Some(Random {
            number: Some(Arc::new(|| 0.25)),
            bytes: Arc::new(|bytes| {
                bytes.fill(7);
                true
            }),
        }),
        tools: vec![runtime::JavaScriptOptions::default().into()],
        ..runtime::Create::default()
    })?;
    let source = "text([Date.now(), performance.now(), Math.random()]);
        text(crypto.getRandomValues(new Uint8Array(1))[0]);";
    // Fresh runs and manual cells read the same sources.
    let fresh = block_on(runtime.js.exec(source))?;
    let cell = runtime.js.spawn_with(source, SpawnOptions::default())?;
    let state = cell.state();
    let expected = [
        Output::Text("[1700000000000,0,0.25]".into()),
        Output::Text("7".into()),
    ];
    assert_eq!(state.status, Status::Ok);
    assert_eq!(state.events, expected.clone().map(Event::Output));
    assert_eq!(fresh.output, expected);
    writeln!(io::stdout(), "{:?}", state.events)?;
    Ok(())
}

// Applications await runs on their own executor. This one parks the thread between wakes.
fn block_on<F: Future>(future: F) -> F::Output {
    struct Unpark(Thread);
    impl Wake for Unpark {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }
    let waker = Arc::new(Unpark(thread::current())).into();
    let mut cx = Context::from_waker(&waker);
    let mut future = pin!(future);
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut cx) {
            return output;
        }
        thread::park();
    }
}
