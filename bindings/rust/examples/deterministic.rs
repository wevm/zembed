//! Replay a seeded cell from its answers and get the same release note.
use std::io::{self, Write};
use zembed::{Call, Sandbox, SpawnOptions, json};

// The note's id comes from the seed and its time from the clock, which the answers record.
const SOURCE: &str = "const id = Math.random().toString(36).slice(2, 8)
const version = await tools.version()
await tools.publish(`${version} ${id} ${new Date().toISOString()}`)";

// The input of the call the cell waits on.
fn waiting(pending: &[Call]) -> io::Result<String> {
    let [Call::Tool { input, .. }] = pending else {
        return Err(io::Error::other("expected the publish call"));
    };
    Ok(input.to_string())
}

fn main() -> io::Result<()> {
    let sandbox = Sandbox::new().map_err(io::Error::other)?;
    let seeded = || {
        SpawnOptions::default()
            .deterministic(7, 1_797_292_800_000.0)
            .id("release-1")
    };

    let mut first = sandbox
        .js
        .spawn_with(SOURCE, seeded())
        .map_err(io::Error::other)?;
    let state = first.resolve(1, json!("1.4.0")).map_err(io::Error::other)?;
    let note = waiting(&state.pending)?;
    let answers = first.take_answers();

    // The replay reads the recorded clock, so it publishes the same note.
    let again = sandbox
        .js
        .spawn_with(SOURCE, seeded().answers(answers))
        .map_err(io::Error::other)?;
    assert_eq!(waiting(&again.state().pending)?, note);
    assert!(note.starts_with("\"1.4.0 tj1ffa "));
    writeln!(io::stdout(), "{}", &note[1..13])
}
