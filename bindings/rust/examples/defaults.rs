//! Share an echo action and a fuel budget. The node feature adds a scoped environment.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{Output, Sandbox, SessionOptions, Status, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut js = sandbox::JavaScriptOptions::default();
    js.limits.max_checks = 10;
    #[cfg(feature = "node")]
    let options = {
        js.sandbox.env = [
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
    let sandbox = Sandbox::create(sandbox::Create::default().programs(vec![
        js.into(),
        sandbox::program("market").action("echo", |_, value| async move { Ok(value) }),
    ]))?;
    let mut session = sandbox.js.session().create(options)?;
    let mut run = pin!(session.exec(if cfg!(feature = "node") {
        "text(await sandbox.market.echo(process.env.OTHER ?? process.env.LABEL))"
    } else {
        "text(await sandbox.market.echo('hello'))"
    }));
    // This action resolves immediately. Applications await the future on their executor.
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
