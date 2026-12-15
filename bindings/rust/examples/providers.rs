//! Supply a deterministic clock and random source for reproducible runs in a web image.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{Clock, Event, Output, Random, Sandbox, SpawnOptions, Status, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // These fixed values suit replay, not cryptographic use.
    let mut tool = sandbox::JavaScriptOptions::default();
    tool.sandbox.exchange = Some(Arc::new(|request| (request == "read").then(|| "ok".into())));
    let sandbox = Sandbox::create(sandbox::Create {
        clock: Some(Clock {
            wall: Arc::new(|| 1_700_000_000_000.0),
            monotonic: Arc::new(|| 42.0),
        }),
        random: Some(Random {
            number: Arc::new(|| 0.25),
            bytes: Arc::new(|bytes| {
                bytes.fill(7);
                true
            }),
        }),
        tools: vec![tool.into()],
        ..sandbox::Create::default()
    })?;
    let source = "text([Date.now(), performance.now(), Math.random()]);
        text(crypto.getRandomValues(new Uint8Array(1))[0]);
        try { text(__zembedHost('exchange', 'read')) } catch { text('denied') }";
    // Fresh runs and manual cells read the same sources. Only grants can narrow the exchange.
    let fresh = block_on(sandbox.js.exec(source))?;
    for exchange in [None, Some(false)] {
        let mut options = SpawnOptions::default();
        options.sandbox.exchange = exchange;
        let cell = sandbox.js.spawn_with(source, options)?;
        let state = cell.state();
        let reply = if exchange.is_none() { "ok" } else { "denied" };
        assert_eq!(state.status, Status::Ok);
        assert_eq!(
            state.events,
            [
                Event::Output(Output::Text("[1700000000000,0,0.25]".into())),
                Event::Output(Output::Text("7".into())),
                Event::Output(Output::Text(reply.into())),
            ]
        );
        writeln!(io::stdout(), "{:?}", state.events)?;
    }
    assert_eq!(
        fresh.output.get(..2),
        Some(
            &[
                Output::Text("[1700000000000,0,0.25]".into()),
                Output::Text("7".into()),
            ][..]
        )
    );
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
