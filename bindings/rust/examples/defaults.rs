//! Share an echo tool and a fuel budget. The node feature adds a scoped environment.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{Os, Output, SessionOptions, Status, Tool, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let echo: Tool<'static> = Box::new(|_, value| Box::pin(async move { Ok(value) }));
    let mut program = os::JavaScriptOptions::default();
    program.tools.insert("echo".into(), echo);
    program.limits.max_checks = 10;
    #[cfg(feature = "node")]
    let options = {
        program.sandbox.env = [
            ("LABEL".into(), "hello".into()),
            ("OTHER".into(), "private".into()),
        ]
        .into();
        let mut options = SessionOptions::default();
        options.sandbox.env = Some(vec!["LABEL".into()]);
        options
    };
    #[cfg(not(feature = "node"))]
    let options = SessionOptions::default();
    let os = Os::with_program(program)?;
    let mut session = os.js.session().create(options)?;
    let mut run = pin!(session.exec(if cfg!(feature = "node") {
        "text(await tools.echo(process.env.OTHER ?? process.env.LABEL))"
    } else {
        "text(await tools.echo('hello'))"
    }));
    // This tool resolves immediately. Applications await the future on their executor.
    for _ in 0..16 {
        if let Poll::Ready(result) = run.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            let result = result?;
            assert_eq!(result.status, Status::Done);
            assert_eq!(result.output, [Output::Text("hello".into())]);
            writeln!(io::stdout(), "{:?}", result.output)?;
            return Ok(());
        }
    }
    Err("echo did not finish".into())
}
