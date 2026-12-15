//! Replay a seeded cell with the same answer and get the same release note.
use std::io::{self, Write};
use zembed::{Event, Language, Output, Sandbox, SpawnOptions, json};

// The note's time and id come from the seed, not the machine, so a replay repeats them.
fn release(sandbox: &Sandbox) -> io::Result<Vec<Event>> {
    let mut cell = sandbox
        .js
        .spawn_with(
            "const id = Math.random().toString(36).slice(2, 8)
             const version: string = await tools.version()
             text(`${version} ${id} ${new Date().toISOString()}`)",
            SpawnOptions::default()
                .language(Language::Ts)
                .deterministic(7, 1_797_292_800_000.0),
        )
        .map_err(io::Error::other)?;
    let [call] = cell.state().pending.as_slice() else {
        return Err(io::Error::other("expected the version call"));
    };
    let id = call.id();
    let state = cell
        .resolve_at(id, json!("1.4.0"), 1_797_327_000_000.0)
        .map_err(io::Error::other)?;
    Ok(state.events.clone())
}

fn main() -> io::Result<()> {
    let sandbox = Sandbox::new().map_err(io::Error::other)?;
    let events = release(&sandbox)?;
    assert_eq!(
        events,
        [Event::Output(Output::Text(
            "1.4.0 tj1ffa 2026-12-15T09:30:00.000Z".into()
        ))]
    );
    assert_eq!(release(&sandbox)?, events);
    writeln!(io::stdout(), "{events:?}")
}
