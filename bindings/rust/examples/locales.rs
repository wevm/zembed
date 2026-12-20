//! Supply an Intl locale file to a sandbox, and refuse a snapshot in a sandbox without it.
use std::io::{self, Write};
use zembed::{Error, Sandbox, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // A snapshot binds the tag and SHA-256 of each locale file its sandbox serves.
    let de = include_bytes!("../../../src/intl/data/de.zint");
    let german = Sandbox::with_tool(sandbox::JavaScriptOptions {
        locales: [("de".to_owned(), de.as_slice().into())].into(),
        ..Default::default()
    })?;
    let snapshot = german.js.spawn("text(await tools.price())")?.snapshot()?;

    let plain = Sandbox::with_tool(sandbox::JavaScriptOptions::default())?;
    let Err(Error::StaleSnapshot(refusal)) = plain.js.restore(&snapshot) else {
        return Err("expected a stale snapshot".into());
    };
    assert_eq!(refusal.as_str(), "locale de missing");
    Ok(writeln!(io::stdout(), "{}", refusal.as_str())?)
}
