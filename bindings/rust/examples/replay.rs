//! Rebuild a deterministic cell after a restart from its stored answers.
use std::io::{self, Write};
use zembed::{Answer, Call, Event, Output, Sandbox, SpawnOptions, json};

// The harness keeps answers, not snapshots. The same seed and answers rebuild the cell.
const SOURCE: &str = "const id = Math.random().toString(36).slice(2, 8)
const version = await tools.version()
const ok = await tools.approve(version)
text(ok ? `ship ${version} ${id}` : 'hold')";

fn seeded() -> SpawnOptions<'static> {
    SpawnOptions::default()
        .deterministic(7, 1_797_292_800_000.0)
        .id("release-1")
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;

    // The first process answers `version`, stores the answers and stops.
    let mut first = sandbox.js.spawn_with(SOURCE, seeded())?;
    first.resolve(1, json!("1.4.0"))?;
    let stored = serde_json::to_string(&first.take_answers())?;
    drop(first);

    // The next process replays them under the run's id and waits on `approve` again.
    let answers: Vec<Answer> = serde_json::from_str(&stored)?;
    let mut cell = sandbox.js.spawn_with(SOURCE, seeded().answers(answers))?;
    let [Call::Tool { id, tool, .. }] = cell.state().pending.as_slice() else {
        return Err("expected the approve call".into());
    };
    assert_eq!(tool, "approve");
    let id = *id;
    let events = cell.resolve(id, true)?.events.clone();
    assert_eq!(
        events,
        [Event::Output(Output::Text("ship 1.4.0 tj1ffa".into()))]
    );
    writeln!(io::stdout(), "{events:?}")?;
    Ok(())
}
