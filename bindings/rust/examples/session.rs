//! Save a waiting turn and carry its answer into the next module.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{ExecOptions, Os, Output, SessionOptions, Status, TurnOptions};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create(zembed::os::Create::default())?;
    let mut session = os.js.session().create(SessionOptions::default())?;
    let mut turn = session.spawn(TurnOptions {
        source: "const count = await tools.count()",
        ..Default::default()
    })?;
    let checkpoint = turn.snapshot()?;
    drop(turn);
    drop(session);

    // Restore the original call rather than dispatching it again.
    let mut resumed = os.js.session().restore(&checkpoint)?;
    let mut active = resumed.current().ok_or("missing turn")?;
    let id = active.state().pending.first().ok_or("missing call")?.id();
    assert_eq!(active.resolve(id, 41)?.status, Status::Done);
    drop(active);

    // This turn needs no host calls or extra slices. Applications await it on their executor.
    let mut next = pin!(resumed.exec(ExecOptions {
        spawn: TurnOptions {
            source: "text(count + 1)",
            ..Default::default()
        },
        ..Default::default()
    }));
    let Poll::Ready(result) = next.as_mut().poll(&mut Context::from_waker(Waker::noop())) else {
        return Err("unexpected pause".into());
    };
    let result = result?;
    assert_eq!(result.status, Status::Done);
    assert_eq!(result.output, [Output::Text("42".into())]);
    writeln!(io::stdout(), "{:?}", result.output)?;
    Ok(())
}
