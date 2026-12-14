//! Run the programs example on the public Rust SDK.
mod native;

use native::{python, usage};
use os::{
    HostError,
    files::{Commit, Mode, Permissions},
};
use serde_json::{Value, json};
use std::{
    env,
    io::{self, Write},
    time::Instant,
};
use zembed::{Call, Event, Os, Output, State, Status, os};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn create() -> Result<Os> {
    Ok(Os::create_lite(os::Create {
        programs: vec![os::javascript([].into()), os::fs(), os::sh()],
        files: vec![("/work/input.json".into(), b"[31,11]".to_vec())],
        ..Default::default()
    })?)
}

fn reader(view: &os::View) -> Result<os::View> {
    Ok(view.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            write: vec![],
        }),
        ..Default::default()
    })?)
}

fn pending(state: &State, name: &str) -> Result<u32> {
    assert_eq!(state.status, Status::Waiting);
    let [Call::Tool { id, tool, .. }] = state.pending.as_slice() else {
        return Err("expected one pending tool".into());
    };
    assert_eq!(tool, name);
    Ok(*id)
}

fn run(os: &Os) -> Result<(u128, u64)> {
    let snapshot = {
        let mut cell = os
            .js
            .spawn("text(await tools.calculate() + '/' + await tools.read())")?;
        pending(cell.state(), "calculate")?;
        cell.snapshot()?
    };
    // Python uses the worker's file grants because Rust has no py program.
    let worker = os.scope(os::Scope {
        programs: Some(["fs", "sh", "jq", "sort", "cat"].map(String::from).into()),
        ..Default::default()
    })?;
    let sorted = worker
        .sh
        .exec("jq -r '.[]' < input.json | sort -n > numbers")?;
    assert_eq!(sorted.exit_code, 0);
    assert_eq!(sorted.stdout, b"");
    assert_eq!(sorted.stderr, b"");
    assert_eq!(worker.fs.read_file(b"numbers", None)?, b"11\n31\n");
    let result = python(
        &worker.fs,
        "total = sum(map(int, open('numbers').read().splitlines()))
with open('log', 'a') as f:
    f.write(str(total))",
    )?;
    assert_eq!(result, json!({"code":0, "stdout":"", "stderr":""}));
    let reader = reader(&worker)?;
    let receipt = reader.sh.exec("cat log")?;
    assert_eq!(receipt.exit_code, 0);
    assert_eq!(receipt.stderr, b"");
    assert_eq!(receipt.stdout, b"42");
    assert!(matches!(
        os.fs.append_file(b"log", b"B")?,
        Commit::Committed { .. }
    ));

    let start = Instant::now();
    let mut cell = os.js.restore(&snapshot)?;
    assert_eq!(cell.state().events, [] as [Event; 0]);
    let calculate = pending(cell.state(), "calculate")?;
    cell.resolve(calculate, serde_json::from_slice::<Value>(&receipt.stdout)?)?;
    let read = pending(cell.state(), "read")?;
    let current = reader.fs.read_file(b"log", None)?;
    let state = cell.resolve(read, String::from_utf8(current)?)?;
    assert_eq!(state.status, Status::Done);
    assert_eq!(state.events, [Event::Output(Output::Text("42/42B".into()))]);
    Ok((start.elapsed().as_nanos(), snapshot.len().try_into()?))
}

fn check() -> Result<()> {
    let os = create()?;
    run(&os)?;
    let reader = reader(&os)?;
    assert_eq!(os.sh.exec("cat /etc/hosts"), Err(HostError::Denied));
    assert_eq!(os.sh.exec("/bin/echo hi"), Err(HostError::Unsupported));
    assert_eq!(
        reader.sh.exec("cat input.json >> log"),
        Err(HostError::Denied)
    );
    let result = python(&reader.fs, "open('log', 'a').write('X')")?;
    assert_ne!(result["code"], 0);
    assert!(
        result["stderr"]
            .as_str()
            .is_some_and(|s| s.contains("PermissionError"))
    );
    assert_eq!(reader.fs.read_file(b"log", None)?, b"42B");
    writeln!(io::stdout(), "ok")?;
    Ok(())
}

fn main() -> Result<()> {
    let mut args = env::args().skip(1);
    let arg = args.next().ok_or("expected check or fleet size")?;
    assert!(args.next().is_none());
    let count = match arg.as_str() {
        "check" => return check(),
        "1" | "10" | "50" => arg.parse()?,
        _ => return Err("expected check, 1, 10 or 50".into()),
    };
    let mut fleet = Vec::new();
    for cold in [true, false] {
        let (before, _) = usage()?;
        let start = Instant::now();
        if cold {
            fleet.reserve_exact(count);
            for _ in 0..count {
                fleet.push(create()?);
            }
        }
        let (mut resume, mut bytes) = (0, 0);
        for os in &fleet {
            if !cold {
                let reset = os.fs.write_file(b"log", b"", Mode::Replace)?;
                assert!(matches!(reset, Commit::Committed { .. }));
            }
            let (ns, size) = run(os)?;
            resume += ns;
            bytes += size;
        }
        let wall = start.elapsed().as_nanos();
        let (after, peak) = usage()?;
        writeln!(
            io::stdout(),
            "{wall},{},{resume},{peak},{bytes},42/42B",
            after - before
        )?;
    }
    Ok(())
}
