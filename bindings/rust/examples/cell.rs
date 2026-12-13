//! Resume a TypeScript module from a raw snapshot and supply its tool result.
use std::io::{self, Write};
use zembed::{Event, Language, Output, Runtime, StartOptions, Status, json};

fn main() -> io::Result<()> {
    // This example uses a fixed clock and seed. Applications supply their platform sources.
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    zembed::WasmHost {
        wall_ms: || 1_700_000_000_000.0,
        monotonic_ms: || 42.0,
        seed: || 7,
    }
    .install();
    let runtime = Runtime::new();
    let tools = serde_json::value::to_raw_value(&["count"])?;
    let mut cell = runtime
        .start(StartOptions {
            all_tools: Some(&tools),
            source: "const n: number = await tools[ALL_TOOLS[0]]({path: 'src'}); text(n + 1)",
            language: Language::Ts,
            ..Default::default()
        })
        .map_err(io::Error::other)?;
    let snapshot = cell.snapshot().map_err(io::Error::other)?;
    drop(cell);

    let mut resumed = runtime.restore(&snapshot).map_err(io::Error::other)?;
    let [call] = resumed.state().pending.as_slice() else {
        return Err(io::Error::other("expected one pending call"));
    };
    let state = resumed
        .resolve(call.id(), json!(41))
        .map_err(io::Error::other)?;
    assert_eq!(state.status, Status::Done);
    assert_eq!(state.events, [Event::Output(Output::Text("42".into()))]);
    writeln!(io::stdout(), "{:?}", state.events)
}
