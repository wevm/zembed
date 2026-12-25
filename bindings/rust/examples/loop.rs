//! Let the runtime run its own tools and answer only the calls the harness owns.
mod support;
use std::io::{self, Write};
use zembed::{Call, Output, Runtime, Value, json, runtime};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::create(runtime::Create {
        tools: vec![
            runtime::javascript(),
            runtime::tool("weather").action("today", |_, _: Value| async { Ok(json!("sunny")) }),
        ],
        ..Default::default()
    })?;

    // The runtime supplies `weather`, so `next` runs it. `approve` reaches the harness.
    let mut cell = runtime.js.spawn(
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
