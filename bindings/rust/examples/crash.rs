//! Play the dying worker or the recovering host of tests/sdk/crash.ts on the Rust SDK.
//! `crash worker CUT` runs in the case directory and aborts at the cut. `crash resume DIR PEER
//! POLICY` restores the snapshot, settles the call from the journal and prints its events.
use std::{
    fs,
    io::{self, Write},
    path::Path,
};
use zembed::{Call, Error, Event, Output, Runtime, SpawnOptions, State, Status, Value, json};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args
        .iter()
        .map(String::as_str)
        .collect::<Vec<_>>()
        .as_slice()
    {
        ["worker", cut] => worker(cut),
        ["resume", dir, peer, policy] => resume(Path::new(dir), peer, policy),
        _ => Err("usage: crash worker CUT | crash resume DIR PEER POLICY".into()),
    }
}

/// The one Code Mode call that every case waits on. A raw snapshot keeps no operation ID.
fn call(operation_id: &str) -> Call {
    Call::Tool {
        id: 1,
        tool: "append".into(),
        input: json!("42"),
        omitted: false,
        operation_id: operation_id.into(),
    }
}

/// Append durably and return the whole file, as a host's tool does.
fn append(file: &Path, input: &str) -> io::Result<String> {
    let mut log = fs::OpenOptions::new()
        .append(true)
        .create(true)
        .open(file)?;
    log.write_all(input.as_bytes())?;
    log.sync_all()?;
    fs::read_to_string(file)
}

/// Create a file that must not exist yet and flush it to disk.
fn record(file: &Path, data: &[u8]) -> io::Result<()> {
    let mut out = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(file)?;
    out.write_all(data)?;
    out.sync_all()
}

/// Print the events in the wire form that the TypeScript host compares.
fn print(events: &[Event]) -> io::Result<()> {
    let items: Vec<Value> = events
        .iter()
        .filter_map(|event| match event {
            Event::Output(Output::Text(text)) => Some(json!({"type": "text", "text": text})),
            _ => None,
        })
        .collect();
    let mut out = io::stdout().lock();
    out.write_all(Value::Array(items).to_string().as_bytes())?;
    out.flush()
}

// Std has no portable way to send itself SIGKILL, so each cut aborts with SIGABRT.
fn worker(cut: &str) -> Result<(), Box<dyn std::error::Error>> {
    let runtime = Runtime::new()?;
    let mut cell = runtime.js.spawn_with(
        "text(await tools.append('42'))",
        SpawnOptions {
            id: Some("crash".into()),
            ..Default::default()
        },
    )?;
    let waiting = State {
        status: Status::Waiting,
        events: vec![Event::Call(call("crash/1"))],
        pending: vec![call("crash/1")].into(),
        error: None,
        value: None,
    };
    assert_eq!(cell.state(), &waiting);
    record(Path::new("snapshot"), &cell.snapshot()?)?;
    if cut == "intent" {
        std::process::abort();
    }
    let value = append(Path::new("log"), "42")?;
    if cut == "append" {
        std::process::abort();
    }
    record(Path::new("reply-1"), value.as_bytes())?;
    if cut == "receipt" {
        std::process::abort();
    }
    // The observer sees output before the host advances its checkpoint.
    let state = cell.resolve(1, value)?;
    assert_eq!(state.status, Status::Ok);
    print(&state.events)?;
    std::process::abort();
}

fn resume(dir: &Path, peer: &str, policy: &str) -> Result<(), Box<dyn std::error::Error>> {
    let file = dir.join("log");
    let runtime = Runtime::new()?;
    let mut cell = runtime.js.restore(&fs::read(dir.join("snapshot"))?)?;
    let restored = State {
        status: Status::Waiting,
        events: vec![],
        pending: vec![call("")].into(),
        error: None,
        value: None,
    };
    assert_eq!(cell.state(), &restored);
    if peer == "restored" {
        append(&file, "B")?;
    }
    // Recovery consults only the journal, never the cut or the current file contents.
    let receipt = dir.join("reply-1");
    if !receipt.exists() {
        let state = cell.reject(1, "uncertain")?;
        assert_eq!(state.status, Status::Failed);
        let message = state.error.as_ref().map(|error| error.message.as_str());
        assert_eq!(message, Some("Error: uncertain"));
        assert_eq!(state.pending, []);
        return Ok(print(&state.events)?);
    }
    let value = match policy {
        "replay" => append(&file, "42")?,
        "overwrite" => {
            fs::write(&file, "42")?;
            fs::read_to_string(&receipt)?
        }
        _ => fs::read_to_string(&receipt)?,
    };
    let state = cell.resolve(1, value.as_str())?;
    assert_eq!(state.status, Status::Ok);
    assert_eq!(state.pending, []);
    let events = state.events.clone();
    assert_eq!(cell.resolve(1, value).err(), Some(Error::UnknownCall));
    Ok(print(&events)?)
}
