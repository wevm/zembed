//! Exchange checkpoints with the other SDKs through tests/sdk/parity.ts.
use std::io::{self, Read, Write};
use zembed::{Call, Event, Language, Limits, Output, Runtime, StartOptions, State, Status, json};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new();
    let mut out = io::stdout().lock();
    let mut input = Vec::new();
    io::stdin().take(8 << 20).read_to_end(&mut input)?;
    if input.is_empty() {
        let mut args = std::env::args().skip(1);
        let mut cell = runtime.start(StartOptions {
            source: &args.next().ok_or("missing source")?,
            language: Language::Ts,
            limits: Limits {
                slice: args.next().ok_or("missing slice")?.parse()?,
                ..Default::default()
            },
            ..Default::default()
        })?;
        describe(cell.state(), &mut out)?;
        writeln!(out)?;
        out.write_all(&cell.snapshot()?)?;
        return Ok(());
    }
    let mut cell = runtime.restore(&input)?;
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
