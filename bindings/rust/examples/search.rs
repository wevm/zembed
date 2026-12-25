//! Let a script find the custom action it needs by words, as a model with many tools does.
mod support;
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Output, Runtime, json, runtime};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let runtime = Runtime::create(runtime::Create::default().tools(vec![
        runtime::tool("slack")
            .action("list_users", |_, _: zembed::Value| async { Ok(json!(["ada"])) })
            .description("Lists the workspace's users.")
            .action("post_message", |_, _: zembed::Value| async { Ok(json!("sent")) })
            .description("Posts a message to a channel."),
        runtime::search(),
    ]))?;

    // The script ranks the actions by its words and reads the best one's path.
    let result = runtime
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
