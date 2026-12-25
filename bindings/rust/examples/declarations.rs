//! Declare a runtime's tools in TypeScript for a model or a host's type checker.
use std::io::{self, Write};
use zembed::{Runtime, json, runtime};

fn main() -> io::Result<()> {
    let runtime = Runtime::create_lite(runtime::Create::default().tools(vec![
        runtime::tool("market")
            .action("quote", |_, _: zembed::Value| async { Ok(json!(42)) })
            .description("Returns the price of `units` units in cents.")
            .schema(r#"{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}"#),
    ]))
    .map_err(io::Error::other)?;

    // Each action's schema becomes its input type, and its description a doc comment.
    let declarations = runtime.declarations().map_err(io::Error::other)?;
    write!(io::stdout(), "{declarations}")
}
