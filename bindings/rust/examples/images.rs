//! Build a setup image from a setup script and start every cell of a runtime from it.
use std::io::{self, Write};
use zembed::{Event, Output, Runtime, image, runtime};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // Setup runs once. Each cell starts from its result.
    let bytes = image::build(&image::BuildOptions {
        scripts: vec!["globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)".into()],
        ..Default::default()
    })?;
    image::validate(&bytes)?;

    let runtime = Runtime::with_tool(runtime::JavaScriptOptions {
        image: Some(bytes.into()),
        ..Default::default()
    })?;
    let cell = runtime.js.spawn("text(money(4200))")?;
    let [Event::Output(Output::Text(text))] = cell.state().events.as_slice() else {
        return Err("expected one text".into());
    };
    assert_eq!(text, "$42.00");
    Ok(writeln!(io::stdout(), "{text}")?)
}
