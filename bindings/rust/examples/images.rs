//! Build a runtime image from a setup script and start every cell of a sandbox from it.
use std::io::{self, Write};
use zembed::{Event, Output, Sandbox, image, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Setup runs once. Each cell starts from its result.
    let bytes = image::build(&image::BuildOptions {
        scripts: vec!["globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)".into()],
        ..Default::default()
    })?;
    image::validate(&bytes)?;

    let sandbox = Sandbox::with_tool(sandbox::JavaScriptOptions {
        image: Some(bytes.into()),
        ..Default::default()
    })?;
    let cell = sandbox.js.spawn("text(money(4200))")?;
    let [Event::Output(Output::Text(text))] = cell.state().events.as_slice() else {
        return Err("expected one text".into());
    };
    assert_eq!(text, "$42.00");
    Ok(writeln!(io::stdout(), "{text}")?)
}
