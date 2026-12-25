//! Count the errors in a log with a shell pipeline on the private files.
mod support;
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Runtime, runtime};

fn main() -> Result<(), Box<dyn Error>> {
    support::block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let runtime = Runtime::create(runtime::Create::default().tools(vec![runtime::sh()]).files(
        vec![(
            "/work/app.log".into(),
            b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
        )],
    ))?;

    // The shell and its utilities run in the runtime. No command reaches the host.
    let result = runtime
        .sh
        .exec("grep ERROR app.log | sort > errors.txt; wc -l < errors.txt")
        .await?;
    assert_eq!(result.stdout, "2\n");
    write!(io::stdout(), "{}", result.stdout)?;
    Ok(())
}
