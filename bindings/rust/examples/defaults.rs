//! Share an echo tool and a fuel budget. The node feature adds a scoped environment.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{ExecOptions, Limits, Output, Runtime, RuntimeOptions, SpawnOptions, Status, Tool};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let echo: Tool<'static> = Box::new(|_, value| Box::pin(async move { Ok(value) }));
    let runtime = Runtime::with_options(RuntimeOptions {
        tools: Some([("echo".into(), echo)].into()),
        limits: Some(Limits {
            max_checks: 10,
            ..Default::default()
        }),
        #[cfg(feature = "node")]
        sandbox: zembed::Sandbox {
            env: [
                ("LABEL".into(), "hello".into()),
                ("OTHER".into(), "private".into()),
            ]
            .into(),
            ..Default::default()
        },
        ..Default::default()
    });
    let mut run = pin!(runtime.exec(ExecOptions {
        spawn: SpawnOptions {
            #[cfg(feature = "node")]
            sandbox: zembed::Grants {
                env: Some(vec!["LABEL".into()]),
                ..Default::default()
            },
            source: if cfg!(feature = "node") {
                "text(await tools.echo(process.env.OTHER ?? process.env.LABEL))"
            } else {
                "text(await tools.echo('hello'))"
            },
            ..Default::default()
        },
        ..Default::default()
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
