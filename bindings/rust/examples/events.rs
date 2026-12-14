//! Observe a session without putting a handler on each turn.
use std::{
    future::Future,
    io::Write,
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{EventKind, ExecOptions, Os, SessionOptions, TurnOptions};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create(zembed::os::Create::default())?;
    let mut session = os.js.session().create(SessionOptions::default())?;
    let subscription = session.on(EventKind::Text, |event| {
        let _ = writeln!(std::io::stdout(), "{event:?}");
    });

    // A single slice needs no executor. Applications can await the turn instead.
    let mut turn = pin!(session.exec(ExecOptions {
        spawn: TurnOptions {
            source: "text(42)",
            ..Default::default()
        },
        ..Default::default()
    }));
    let Poll::Ready(result) = turn.as_mut().poll(&mut Context::from_waker(Waker::noop())) else {
        return Err("unexpected pause".into());
    };
    result?;
    drop(subscription);
    Ok(())
}
