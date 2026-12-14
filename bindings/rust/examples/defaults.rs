//! Share an echo tool and a fuel budget. The node feature adds a scoped environment.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{Os, Output, SessionOptions, Status, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut program =
        os::JavaScriptOptions::default().tool("echo", |_, value| async move { Ok(value) });
    program.limits.max_checks = 10;
    #[cfg(feature = "node")]
    let options = {
        let env = [
            ("LABEL".into(), "hello".into()),
            ("OTHER".into(), "private".into()),
        ]
        .into();
        os::Create {
            permissions: Some(os::Permissions {
                env: vec!["LABEL".into()],
                ..Default::default()
            }),
            providers: zembed::Providers {
                env,
                ..Default::default()
            },
            ..Default::default()
        }
    };
    #[cfg(not(feature = "node"))]
    let options = os::Create::default();
    let os = Os::create(options.programs(vec![program.into()]))?;
    let mut session = os.js.session().create(SessionOptions::default())?;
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
