//! Attach JSON context to one cell and receive its one-way messages as events.
use std::io::{self, Write};
use zembed::{Event, Output, Sandbox, SpawnOptions, json};

fn main() -> io::Result<()> {
    let sandbox = Sandbox::new().map_err(io::Error::other)?;

    // The source stays fixed. Only the context changes between cells.
    let cell = sandbox
        .js
        .spawn_with(
            "import * as cell from 'zembed:cell'
            cell.emit('progress', { user: cell.context.user })
            text(cell.context.user + ' has ' + cell.context.items.length + ' items')",
            SpawnOptions::default().context(json!({"user": "Ada", "items": [1, 2]})),
        )
        .map_err(io::Error::other)?;

    // The message arrives as an event before the text and never joins the output.
    let [Event::Message { data, .. }, Event::Output(Output::Text(text))] =
        cell.state().events.as_slice()
    else {
        return Err(io::Error::other("expected a message and a text event"));
    };
    assert_eq!(data, &json!({"user": "Ada"}));
    assert_eq!(text, "Ada has 2 items");
    writeln!(io::stdout(), "{text}")
}
