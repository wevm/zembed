//! Call one tool from the shell, Python and JavaScript, on the files they share.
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
        runtime::python(),
        runtime::sh(),
        runtime::tool("market").action("price", |_, item: String| async move {
            Ok(json!(if item == "tea" { 21 } else { 4 }))
        }),
    ]))?;

    // Each script adds a price to the total in the shared file.
    runtime.sh.exec("market.price tea > total.txt").await?;
    runtime
        .py
        .exec(
            "total = int(open('total.txt').read()) + tools.market.price('milk')\n\
             open('total.txt', 'w').write(str(total))",
            &runtime::PythonOptions::default(),
        )
        .await?;
    let result = runtime
        .js
        .exec(
            "const total = await tools.fs.readFile('total.txt', 'utf8')\n\
             text(Number(total) + (await tools.market.price('tea')))",
        )
        .await?;
    assert_eq!(result.output, [Output::Text("46".into())]);
    writeln!(io::stdout(), "{:?}", result.output)?;
    Ok(())
}
