//! Resume a TypeScript module from a raw snapshot and supply its tool result.
use std::io::{self, Write};
use zembed::{Event, Language, Limits, Os, Output, SpawnOptions, Status, json};

fn main() -> io::Result<()> {
    // This example uses a fixed clock and seed. Applications supply their platform sources.
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    zembed::WasmHost {
        wall_ms: || 1_700_000_000_000.0,
        monotonic_ms: || 42.0,
        seed: || 7,
    }
    .install();
    let os = Os::create(zembed::os::Create::default()).map_err(io::Error::other)?;
    let tools = serde_json::value::to_raw_value(&["count"])?;
    let mut cell = os
        .js
        .spawn(SpawnOptions {
            all_tools: Some(&tools),
            source: "const n: number = await tools[ALL_TOOLS[0]]({path: 'src'});
                     let total = 0; for (let i = 1; i <= n; i++) total += i; text(total)",
            language: Language::Ts,
            limits: Limits {
                slice: 1001,
                ..Default::default()
            },
            ..Default::default()
        })
        .map_err(io::Error::other)?;
    let snapshot = cell.snapshot().map_err(io::Error::other)?;
    drop(cell);

    let mut resumed = os.js.restore(&snapshot).map_err(io::Error::other)?;
    let [call] = resumed.state().pending.as_slice() else {
        return Err(io::Error::other("expected one pending call"));
    };
    let status = resumed
        .resolve(call.id(), json!(10_000))
        .map_err(io::Error::other)?
        .status;
    assert_eq!(status, Status::Paused);
    for _ in 0..64 {
        if resumed.proceed().map_err(io::Error::other)?.status != Status::Paused {
            break;
        }
    }
    let state = resumed.state();
    assert_eq!(state.status, Status::Done);
    // The inclusive sum is 10,000 × 10,001 / 2, even across partial slices.
    assert_eq!(
        state.events,
        [Event::Output(Output::Text("50005000".into()))]
    );
    writeln!(io::stdout(), "{:?}", state.events)
}
