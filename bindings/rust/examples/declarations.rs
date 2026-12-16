//! Declare a sandbox's tools in TypeScript for a model or a host's type checker.
use std::io::{self, Write};
use zembed::{Sandbox, json, sandbox};

fn main() -> io::Result<()> {
    let sandbox = Sandbox::create_lite(sandbox::Create::default().tools(vec![
        sandbox::tool("market")
            .action("quote", |_, _: zembed::Value| async { Ok(json!(42)) })
            .description("Returns the price of `units` units in cents.")
            .schema(r#"{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}"#),
    ]))
    .map_err(io::Error::other)?;

    // Each action's schema becomes its input type, and its description a doc comment.
    let declarations = sandbox.declarations().map_err(io::Error::other)?;
    write!(io::stdout(), "{declarations}")
}
