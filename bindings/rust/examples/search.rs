//! Let a script find the custom action it needs by words, as a model with many tools does.
mod support;
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Output, Sandbox, json, sandbox};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::create(sandbox::Create::default().tools(vec![
        sandbox::tool("slack")
            .action("list_users", |_, _: zembed::Value| async { Ok(json!(["ada"])) })
            .description("Lists the workspace's users.")
            .action("post_message", |_, _: zembed::Value| async { Ok(json!("sent")) })
            .description("Posts a message to a channel."),
        sandbox::search(),
    ]))?;

    // The script ranks the actions by its words and reads the best one's path.
    let result = sandbox
        .js
        .exec("const { items } = await search('post a message')\ntext(items[0].path)")
        .await?;
    assert_eq!(
        result.output,
        [Output::Text("tools.slack.post_message".into())]
    );
    writeln!(io::stdout(), "{:?}", result.output)?;
    Ok(())
}
