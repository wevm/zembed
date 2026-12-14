//! Run JavaScript with one granted price lookup.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{Output, Sandbox, json, sandbox};

fn main() -> io::Result<()> {
    let sandbox = Sandbox::with_program(
        sandbox::program("market").action("price", |_, _| async { Ok(json!(21)) }),
    )
    .map_err(io::Error::other)?;
    let view = sandbox
        .scope(sandbox::Scope::default().programs(vec!["js".into(), "market".into()]))
        .map_err(io::Error::other)?;
    assert_eq!(view.capabilities().permissions, None);
    let mut run = pin!(
        view.js
            .exec("const n: number = await sandbox.market.price(); text(2 * n)")
    );
    // This action resolves immediately. Applications await the run on their executor.
    for _ in 0..16 {
        if let Poll::Ready(result) = run.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            let result = result.map_err(io::Error::other)?;
            assert_eq!(result.status, sandbox::Outcome::Exited(0));
            assert_eq!(result.output, [Output::Text("42".into())]);
            view.revoke();
            assert_eq!(
                view.fs.read_text("price", None),
                Err(sandbox::HostError::Closed)
            );
            return writeln!(io::stdout(), "{:?}", result.output);
        }
    }
    Err(io::Error::other("price did not finish"))
}
