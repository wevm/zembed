//! Exchange checkpoints with the other SDKs through tests/sdk/parity.ts.
use std::io::{self, Read, Write};
use zembed::{
    Call, Event, Language, Limits, Os, Output, SessionOptions, SpawnOptions, State, Status,
    TurnLimits, TurnOptions, json,
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create(zembed::os::Create::default())?;
    let mut out = io::stdout().lock();
    let mut input = Vec::new();
    io::stdin().take(8 << 20).read_to_end(&mut input)?;
    let mut args = std::env::args().skip(1);
    let source = args.next();
    let slice = args.next();
    if let Some(next) = args.next() {
        let mut session = if input.is_empty() {
            os.js.session().create(SessionOptions::default())?
        } else {
            os.js.session().restore(&input)?
        };
        let turn = session.spawn(TurnOptions {
            source: if input.is_empty() {
                source.as_deref().ok_or("missing source")?
            } else {
                &next
            },
            language: if input.is_empty() {
                Language::Ts
            } else {
                Language::Js
            },
            limits: TurnLimits {
                slice: slice.ok_or("missing slice")?.parse()?,
                ..Default::default()
            },
        })?;
        describe(turn.state(), &mut out)?;
        drop(turn);
        writeln!(out)?;
        if input.is_empty() {
            out.write_all(&session.snapshot()?)?;
        }
        return Ok(());
    }
    if input.is_empty() {
        let mut cell = os.js.spawn(SpawnOptions {
            source: &source.ok_or("missing source")?,
            language: Language::Ts,
            limits: Limits {
                slice: slice.ok_or("missing slice")?.parse()?,
                ..Default::default()
            },
            ..Default::default()
        })?;
        describe(cell.state(), &mut out)?;
        writeln!(out)?;
        out.write_all(&cell.snapshot()?)?;
        return Ok(());
    }
    let mut cell = os.js.restore(&input)?;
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
