//! Transfer a waiting JavaScript cell between SDK hosts without replaying its call.
use std::io::{self, Read, Write};
use zembed::{Call, Event, Language, Limits, Os, Output, SpawnOptions, State, Status};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

// The initial interval plus nine checks grant 100,000 fuel.
const MAX_CHECKS: u64 = 9;

fn waiting(state: &State, expected: (u32, &str)) -> Result<()> {
    assert_eq!(state.status, Status::Waiting);
    assert_eq!(state.error, None);
    let [
        Call::Tool {
            id,
            tool,
            input,
            omitted,
        },
    ] = state.pending.as_slice()
    else {
        return Err("expected one pending tool".into());
    };
    assert!(*omitted);
    assert!(input.is_null());
    assert_eq!((*id, tool.as_str()), expected);
    Ok(())
}

fn fresh(state: &State, expected: (u32, &str)) -> Result<()> {
    waiting(state, expected)?;
    let [Event::Call(call)] = state.events.as_slice() else {
        return Err("expected one new tool call".into());
    };
    assert_eq!(state.pending, std::slice::from_ref(call));
    Ok(())
}

fn main() -> Result<()> {
    let args: Vec<_> = std::env::args().skip(1).take(4).collect();
    let os = Os::new()?;
    let mut out = io::stdout().lock();
    match args.as_slice() {
        [mode, source] if mode == "start" => {
            let options = SpawnOptions::from(source.as_str())
                .language(Language::Js)
                .max_checks(MAX_CHECKS);
            let mut cell = os.js.spawn(options)?;
            fresh(cell.state(), (1, "calculate"))?;
            let bytes = cell.snapshot()?;
            out.write_all(&bytes)?;
            out.flush()?;
            if std::env::var("TRANSFER_LIVE").as_deref() == Ok("1") {
                writeln!(io::stderr(), "{}", bytes.len())?;
                io::stdin().read_exact(&mut [0])?;
            }
        }
        [mode] if mode == "inspect" => {
            let mut cell = restore(&os, (1, "calculate"))?;
            let state = cell.reject(1, "uncertain")?;
            assert_eq!(state.status, Status::Failed);
            assert!(state.pending.is_empty());
            assert!(state.events.is_empty());
            let message = &state.error.as_ref().ok_or("missing diagnostic")?.message;
            assert_eq!(message, "Error: uncertain");
            out.write_all(message.trim_start_matches("Error: ").as_bytes())?;
        }
        [mode, receipt] if mode == "deliver" => {
            let mut cell = deliver(&os, receipt)?;
            out.write_all(&cell.snapshot()?)?;
        }
        [mode, current] if mode == "finish" => {
            let mut cell = restore(&os, (2, "read"))?;
            out.write_all(finish(&mut cell, current)?)?;
        }
        [mode, receipt, current] if mode == "resume" => {
            let mut cell = deliver(&os, receipt)?;
            out.write_all(finish(&mut cell, current)?)?;
        }
        _ => return Err("expected start, inspect, deliver, finish or resume".into()),
    }
    out.flush()?;
    Ok(())
}

fn restore(os: &Os, expected: (u32, &str)) -> Result<zembed::Cell> {
    let mut input = Vec::new();
    io::stdin().take(8 << 20).read_to_end(&mut input)?;
    let limits = Limits {
        max_checks: MAX_CHECKS,
        ..Limits::default()
    };
    let cell = os.js.restore_with_limits(&input, limits)?;
    waiting(cell.state(), expected)?;
    assert!(cell.state().events.is_empty());
    Ok(cell)
}

fn deliver(os: &Os, receipt: &str) -> Result<zembed::Cell> {
    let mut cell = restore(os, (1, "calculate"))?;
    fresh(cell.resolve(1, receipt)?, (2, "read"))?;
    Ok(cell)
}

fn finish<'a>(cell: &'a mut zembed::Cell, current: &str) -> Result<&'a [u8]> {
    let state = cell.resolve(2, current)?;
    assert_eq!(state.status, Status::Done);
    assert_eq!(state.error, None);
    assert!(state.pending.is_empty());
    let [Event::Output(Output::Text(text))] = state.events.as_slice() else {
        return Err("expected one final text event".into());
    };
    Ok(text.as_bytes())
}
