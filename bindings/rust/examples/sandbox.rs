//! Supply deterministic clock and entropy providers for a reproducible web cell.
use std::{
    io::{self, Write},
    sync::Arc,
};
use zembed::{Clock, Event, Os, Output, SpawnOptions, Status, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // These fixed values suit replay, not cryptographic use.
    let os = Os::create(os::Create {
        permissions: Some(os::Permissions {
            exchange: true,
            ..Default::default()
        }),
        providers: zembed::Providers {
            clock: Some(Clock {
                wall: Arc::new(|| 1_700_000_000_000.0),
                monotonic: Arc::new(|| 42.0),
            }),
            bytes: Some(Arc::new(|bytes| {
                bytes.fill(7);
                true
            })),
            exchange: Some(Arc::new(|request| (request == "read").then(|| "ok".into()))),
            ..Default::default()
        },
        ..Default::default()
    })?;
    for bytes in [None, Some(false)] {
        let mut options = SpawnOptions::from(
            "text(performance.now());
            try { text(__zembedHost('exchange', 'read')) } catch { text('denied') }
            try { text(crypto.getRandomValues(new Uint8Array(1))[0]) }
            catch { text('denied') }",
        );
        options.permissions.bytes = bytes;
        options.permissions.exchange = bytes;
        let cell = os.js.spawn(options)?;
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
