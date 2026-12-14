//! Supply deterministic clock and entropy providers for a reproducible web cell.
use std::{
    io::{self, Write},
    sync::Arc,
};
use zembed::{Clock, Event, Grants, Os, Output, Sandbox, SpawnOptions, Status, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // These fixed values suit replay, not cryptographic use.
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
                sandbox: Sandbox {
                    clock: Some(Clock {
                        wall: Arc::new(|| 1_700_000_000_000.0),
                        monotonic: Arc::new(|| 42.0),
                    }),
                    bytes: Some(Arc::new(|bytes| {
                        bytes.fill(7);
                        true
                    })),
                    ..Default::default()
                },
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    for bytes in [None, Some(false)] {
        let cell = os.js.spawn(SpawnOptions {
            sandbox: Grants {
                bytes,
                ..Default::default()
            },
            source: "text(performance.now());
                     try { text(crypto.getRandomValues(new Uint8Array(1))[0]) }
                     catch { text('denied') }",
            ..Default::default()
        })?;
        let state = cell.state();
        let draw = if bytes.is_none() { "7" } else { "denied" };
        assert_eq!(state.status, Status::Done);
        assert_eq!(
            state.events,
            [
                Event::Output(Output::Text("42".into())),
                Event::Output(Output::Text(draw.into())),
            ]
        );
        writeln!(io::stdout(), "{:?}", state.events)?;
    }
    Ok(())
}
