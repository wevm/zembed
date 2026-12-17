//! Let the sandbox run its own tools and answer only the calls the harness owns.
mod support;
use std::io::{self, Write};
use zembed::{Call, Output, Sandbox, Value, json, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::javascript(),
            sandbox::tool("weather").action("today", |_, _: Value| async { Ok(json!("sunny")) }),
        ],
        ..Default::default()
    })?;

    // The sandbox supplies `weather`, so `next` runs it. `approve` reaches the harness.
    let mut cell = sandbox.js.spawn(
        "const sky = await tools.weather.today()
         const ok = await tools.approve({ plan: 'picnic', sky })
         text(ok ? 'picnic is on' : 'stay in')",
    )?;
    let mut out = io::stdout().lock();
    while let Some(state) = cell.next().await? {
        let calls = state.pending.clone();
        for call in calls {
            if let Call::Tool {
                id, tool, input, ..
            } = call
            {
                writeln!(out, "{tool} {input}")?;
                cell.resolve(id, true)?;
            }
        }
    }
    let run = cell.result().ok_or("no result")??;
    assert_eq!(run.output, [Output::Text("picnic is on".into())]);
    writeln!(out, "{:?}", run.output)?;
    Ok(())
}
