//! Supply an Intl locale file to a runtime, and refuse a snapshot in a runtime without it.
use std::io::{self, Write};
use zembed::{Error, Runtime, runtime};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // A snapshot binds the tag and SHA-256 of each locale file its runtime serves.
    let de = include_bytes!("../../../src/intl/data/de.zint");
    let german = Runtime::with_tool(runtime::JavaScriptOptions {
        locales: [("de".to_owned(), de.as_slice().into())].into(),
        ..Default::default()
    })?;
    let snapshot = german.js.spawn("text(await tools.price())")?.snapshot()?;

    let plain = Runtime::with_tool(runtime::JavaScriptOptions::default())?;
    let Err(Error::StaleSnapshot(refusal)) = plain.js.restore(&snapshot) else {
        return Err("expected a stale snapshot".into());
    };
    assert_eq!(refusal.as_str(), "locale de missing");
    writeln!(io::stdout(), "{}", refusal.as_str())?;

    // A native host names every embedded locale at once, which binds all 59 tags.
    let builtin = Runtime::with_tool(runtime::JavaScriptOptions {
        locales: runtime::Locales::builtin(),
        ..Default::default()
    })?;
    let snapshot = builtin.js.spawn("text(await tools.price())")?.snapshot()?;
    let Err(Error::StaleSnapshot(refusal)) = plain.js.restore(&snapshot) else {
        return Err("expected a stale snapshot".into());
    };
    assert_eq!(refusal.as_str(), "locale ar missing");
    Ok(writeln!(io::stdout(), "{}", refusal.as_str())?)
}
