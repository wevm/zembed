//! Observe a session without putting a handler on each turn.
use std::{
    future::Future,
    io::Write,
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{EventKind, Sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut session = sandbox.js.new_session()?;
    let subscription = session.on(EventKind::Text, |event| {
        let _ = writeln!(std::io::stdout(), "{event:?}");
    });

    // A single slice needs no executor. Applications can await the turn instead.
    let mut turn = pin!(session.exec("text(42)"));
    let Poll::Ready(result) = turn.as_mut().poll(&mut Context::from_waker(Waker::noop())) else {
        return Err("unexpected pause".into());
    };
    result?;
    drop(subscription);
    Ok(())
}
