//! Supply deterministic clock and entropy providers for a reproducible web cell.
use std::{
    io::{self, Write},
    sync::Arc,
};
use zembed::{Clock, Event, Output, Sandbox, SpawnOptions, Status, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // These fixed values suit replay, not cryptographic use.
    let mut tool = sandbox::JavaScriptOptions::default();
    tool.sandbox.clock = Some(Clock {
        wall: Arc::new(|| 1_700_000_000_000.0),
        monotonic: Arc::new(|| 42.0),
    });
    tool.sandbox.bytes = Some(Arc::new(|bytes| {
        bytes.fill(7);
        true
    }));
    tool.sandbox.exchange = Some(Arc::new(|request| (request == "read").then(|| "ok".into())));
    let sandbox = Sandbox::with_tool(tool)?;
    for bytes in [None, Some(false)] {
        let mut options = SpawnOptions::default();
        options.sandbox.bytes = bytes;
        options.sandbox.exchange = bytes;
        let cell = sandbox.js.spawn_with(
            "text(performance.now());
            try { text(__zembedHost('exchange', 'read')) } catch { text('denied') }
            try { text(crypto.getRandomValues(new Uint8Array(1))[0]) }
            catch { text('denied') }",
            options,
        )?;
        let state = cell.state();
        let draw = if bytes.is_none() { "7" } else { "denied" };
        assert_eq!(state.status, Status::Done);
        assert_eq!(
            state.events,
            [
                Event::Output(Output::Text("42".into())),
                Event::Output(Output::Text(
                    if bytes.is_none() { "ok" } else { "denied" }.into()
                )),
                Event::Output(Output::Text(draw.into())),
            ]
        );
        writeln!(io::stdout(), "{:?}", state.events)?;
    }
    Ok(())
}
