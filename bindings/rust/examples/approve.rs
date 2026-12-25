//! Answer a synchronous call that the runtime does not supply, while the cell waits inside it.
use zembed::{Event, Output, Runtime, runtime};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::with_tool(
        runtime::tool("ledger").sync_action("total", |(): ()| Ok(zembed::json!(42))),
    )?;
    // The guest reads the approval without `await`, so the cell stops inside the call.
    let mut cell = runtime.js.spawn(
        "
    const approved = tools.ledger.approve('coffee')
    text(approved ? tools.ledger.total() : 0)
    ",
    )?;
    let id = cell.state().pending.first().ok_or("missing approval")?.id();

    // The answer returns from the call at the same point.
    let state = cell.resolve(id, true)?;
    assert_eq!(state.events, [Event::Output(Output::Text("42".into()))]);
    let mut stdout = std::io::stdout().lock();
    std::io::Write::write_all(&mut stdout, b"42\n")?;
    Ok(())
}
