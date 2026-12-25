//! Inspect a script before it runs, to run it here only when every command can.
use std::{
    error::Error,
    io::{self, Write},
};
use zembed::{Runtime, runtime};

fn main() -> Result<(), Box<dyn Error>> {
    let runtime = Runtime::create(
        runtime::Create::default()
            .tools(vec![runtime::fs(), runtime::sh()])
            .files(vec![(
                "/work/app.log".into(),
                b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
            )]),
    )?;

    // No command runs. `deploy` is unknown here, so the whole script belongs elsewhere.
    let report = runtime
        .sh
        .inspect("grep -c ERROR app.log && deploy --env prod")?;
    let kinds: Vec<_> = report.commands.iter().map(|c| c.kind).collect();
    let expected = [runtime::CommandKind::Utility, runtime::CommandKind::Unknown];
    assert_eq!(kinds, expected);
    assert!(!report.runnable);
    writeln!(io::stdout(), "{kinds:?} {}", report.runnable)?;
    Ok(())
}
