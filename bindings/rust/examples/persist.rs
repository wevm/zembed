//! Keep shell and Python edits in a store, and read them from a new owner's JavaScript.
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
    // Shell and Python write a build number on the stored files.
    let store = sandbox::Store::memory()?;
    let create = || sandbox::Create {
        store: Some(store.clone()),
        ..sandbox::Create::default().tools(vec![
            sandbox::javascript(),
            sandbox::sh(),
            sandbox::python(),
            sandbox::fs(),
        ])
    };
    let sandbox = Sandbox::create(create())?;
    sandbox.sh.exec("printf 120 > build").await?;
    let options = sandbox::PythonOptions::default();
    let source = "n = int(open('build').read())
open('build', 'w').write(str(n + 8))";
    sandbox.py.exec(source, &options).await?;

    // Each script committed its edits, so a new owner needs no checkpoint.
    let next = Sandbox::restore(create())?;
    let run = next
        .js
        .exec("text(await tools.fs.readFile('build', 'utf8'))")
        .await?;
    let Some(Output::Text(build)) = run.output.first() else {
        return Err("expected text".into());
    };
    assert_eq!(build, "128");
    writeln!(io::stdout(), "{build}")?; // 128
    Ok(())
}
