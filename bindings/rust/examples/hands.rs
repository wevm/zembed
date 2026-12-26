//! Send a command the runtime has to a hand, and keep the rest of the pipeline here.
mod support;
use serde_json::{Value, json};
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Call, Runtime, runtime};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let runtime = Runtime::create(runtime::Create::default().tools(vec![runtime::sh()]))?;
    let mut script = runtime.sh.spawn_with(
        "grep -r TODO src | wc -l",
        runtime::ScriptOptions {
            host_commands: vec!["grep".into()],
            ..runtime::ScriptOptions::default()
        },
    )?;

    // A real harness runs `argv` on its hand.
    while let Some(state) = script.next().await? {
        for call in state.pending.clone() {
            let Call::Tool { id, input, .. } = call else {
                continue;
            };
            writeln!(io::stdout(), "{input}")?; // {"argv":["grep", …], …}
            let stdout = "src/a.ts:TODO\nsrc/b.ts:TODO\n";
            script.resolve(id, json!({ "status": 0, "stdout": stdout }))?;
        }
    }

    let result = script.result().ok_or("missing result")??;
    let value = result.value.ok_or("missing value")?;
    assert_eq!(value.get("stdout").and_then(Value::as_str), Some("2\n"));
    Ok(())
}
