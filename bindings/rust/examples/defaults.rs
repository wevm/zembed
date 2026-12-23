//! Share an echo action and a fuel budget. The node feature adds a scoped environment.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{Output, Sandbox, SessionOptions, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut js = sandbox::JavaScriptOptions::default();
    js.limits.max_checks = Some(10);
    let sandbox = Sandbox::create(sandbox::Create {
        env: [
            ("LABEL".into(), "hello".into()),
            ("OTHER".into(), "private".into()),
        ]
        .into(),
        tools: vec![
            js.into(),
            sandbox::tool("market").action("echo", |_, value| async move { Ok(value) }),
        ],
        ..Default::default()
    })?;
    let mut session = sandbox.js.session().create(SessionOptions::default())?;
    let turn = block(session.exec("text(await tools.market.echo('hello'))"))??;
    assert_eq!(turn.output, [Output::Text("hello".into())]);
    // A scope keeps only LABEL, so Node runs read no other variable.
    #[cfg(feature = "node")]
    {
        let view = sandbox.scope(sandbox::Scope {
            permissions: Some(sandbox::files::Permissions {
                env: Some(vec!["LABEL".into()]),
                ..Default::default()
            }),
            ..Default::default()
        })?;
        let read = "text(await tools.market.echo(process.env.OTHER ?? process.env.LABEL))";
        let run = block(view.js.exec(read))??;
        assert_eq!(run.output, [Output::Text("hello".into())]);
    }
    writeln!(io::stdout(), "{:?}", turn.output)?;
    Ok(())
}

// These actions resolve immediately. Applications await the futures on their executor.
fn block<T>(future: impl Future<Output = T>) -> Result<T, Box<dyn std::error::Error>> {
    let mut future = pin!(future);
    for _ in 0..16 {
        if let Poll::Ready(value) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(value);
        }
    }
    Err("echo did not finish".into())
}
