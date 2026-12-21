//! Stop a hung build script at the fuel of the cell that started it.
mod support;
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Output, Sandbox, sandbox};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::create(
        sandbox::Create::default().tools(vec![sandbox::javascript(), sandbox::sh()]),
    )?;

    // Each script borrows half the fuel its cell holds, so the hung build stops at its loan
    // and the cell keeps the rest for the lint.
    let result = sandbox
        .js
        .exec_with(
            "
    const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
    const lint = await tools.sh.exec('echo clean')
    text(build + ' ' + lint.stdout)
",
            sandbox::Exec::default().fuel(2_000_000),
        )
        .await?;
    let Some(Output::Text(text)) = result.output.first() else {
        return Err("expected text".into());
    };
    assert_eq!(text, "Limit clean\n");
    write!(io::stdout(), "{text}")?;
    Ok(())
}
