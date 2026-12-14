//! Exchange checkpoints with the other SDKs through tests/sdk/parity.ts.
use std::{
    future::Future,
    io::{self, Read, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{
    Call, Error, Event, ExecOptions, Language, Output, Sandbox, SpawnOptions, State, Status,
    TurnLimits, TurnOptions, json, sandbox,
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::new()?;
    let mut out = io::stdout().lock();
    let mut args = std::env::args().skip(1);
    let source = args.next();
    let slice = args.next();
    if source.as_deref() == Some("--nested") {
        let result = drive(sandbox.js.exec(&slice.ok_or("missing source")?))??;
        let (sandbox::Outcome::Exited(0), Some(Output::Text(text))) =
            (result.status, result.output.first())
        else {
            return Err("expected a successful text result".into());
        };
        write!(out, "{text}")?;
        return Ok(());
    }
    let mut input = Vec::new();
    io::stdin().take(8 << 20).read_to_end(&mut input)?;
    if let Some(next) = args.next() {
        if source.as_deref() == Some("--admission") {
            return admission(&sandbox, &slice.ok_or("missing source")?, &next);
        }
        let mut session = if input.is_empty() {
            sandbox.js.new_session()?
        } else {
            sandbox.js.session().restore(&input)?
        };
        let turn = session.spawn_with(
            if input.is_empty() {
                source.as_deref().ok_or("missing source")?
            } else {
                &next
            },
            TurnOptions {
                language: if input.is_empty() {
                    Language::Ts
                } else {
                    Language::Js
                },
                limits: TurnLimits {
                    slice: slice.ok_or("missing slice")?.parse()?,
                    max_checks: 0,
                },
            },
        )?;
        describe(turn.state(), &mut out)?;
        drop(turn);
        writeln!(out)?;
        if input.is_empty() {
            out.write_all(&session.snapshot()?)?;
        }
        return Ok(());
    }
    if input.is_empty() {
        let mut cell = sandbox.js.spawn_with(
            source.as_deref().ok_or("missing source")?,
            SpawnOptions::default()
                .language(Language::Ts)
                .slice(slice.ok_or("missing slice")?.parse()?),
        )?;
        describe(cell.state(), &mut out)?;
        writeln!(out)?;
        out.write_all(&cell.snapshot()?)?;
        return Ok(());
    }
    let mut cell = sandbox.js.restore(&input)?;
    describe(cell.state(), &mut out)?;
    for _ in 0..1024 {
        let state = match cell.state().status {
            Status::Paused => cell.proceed()?,
            Status::Waiting => match cell.state().pending.last().ok_or("no call")?.id() {
                2 => cell.reject(2, "denied")?,
                id => cell.resolve(id, json!(42))?,
            },
            _ => {
                writeln!(out)?;
                return Ok(());
            }
        };
        if state.status != Status::Paused {
            describe(state, &mut out)?;
        }
    }
    Err("too many steps".into())
}

// The private file actions resolve immediately. The driver yields between replies.
fn drive<F: Future>(future: F) -> io::Result<F::Output> {
    let mut run = pin!(future);
    for _ in 0..1024 {
        if let Poll::Ready(result) = run.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            return Ok(result);
        }
    }
    Err(io::Error::other("too many steps"))
}

fn admission(
    sandbox: &Sandbox,
    source: &str,
    script: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    let mut session = sandbox.js.new_session()?;
    let denied = drive(session.exec_with(
        source,
        ExecOptions {
            tools: Some(vec![]),
            ..ExecOptions::default()
        },
    ))?;
    assert_eq!(denied, Err(Error::Denied));
    let allowed = drive(session.exec_with(
        source,
        ExecOptions {
            tools: Some(vec!["js".into()]),
            ..ExecOptions::default()
        },
    ))??;
    assert_eq!(allowed.status, Status::Done);
    assert_eq!(allowed.output, [Output::Text("42".into())]);

    let result = drive(sandbox.js.exec(script))??;
    assert_eq!(
        result.status,
        sandbox::Outcome::Limited(sandbox::Limit::Operations)
    );
    assert_eq!(result.output, [Output::Text("before".into())]);
    let probe = sandbox
        .fs
        .write_file(b"partial", b"ok", sandbox::files::Mode::Create)?;
    assert!(matches!(probe, sandbox::files::Commit::Committed { .. }));
    Ok(())
}

fn describe(state: &State, out: &mut impl Write) -> io::Result<()> {
    write!(out, "{}[", format!("{:?}", state.status).to_lowercase())?;
    for call in &state.pending {
        write!(out, "{},", call.id())?;
    }
    write!(out, "]")?;
    for event in &state.events {
        match event {
            Event::Call(Call::Tool {
                id, tool, input, ..
            }) => write!(out, "{tool}:{id}:{input}|"),
            Event::Call(Call::Timer { id, delay_ms }) => write!(out, "setTimeout:{id}:{delay_ms}|"),
            Event::Output(Output::Text(text)) => write!(out, "text:{text}|"),
            Event::Store { key, value } => write!(out, "{key}={value}|"),
            Event::Cleared(id) => write!(out, "clear:{id}|"),
            Event::Yield => write!(out, "yield|"),
            Event::Output(Output::Image { .. }) => Err(io::Error::other("unexpected image")),
        }?;
    }
    Ok(())
}
