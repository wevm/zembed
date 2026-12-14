//! Run the programs example on the public Rust SDK.
use os::{
    HostError,
    files::{Commit, Mode, Permissions},
};
use serde_json::Value;
use std::{
    env,
    io::{self, Write},
    mem::MaybeUninit,
    time::Instant,
};
use zembed::{Call, Event, Os, Output, State, Status, os};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn usage() -> io::Result<(i64, i64)> {
    let mut usage = MaybeUninit::uninit();
    // SAFETY: The kernel writes one rusage to exclusive storage on success.
    if unsafe { libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: The successful call initialized both counters and maxrss.
    let usage = unsafe { usage.assume_init() };
    let ns = |t: libc::timeval| t.tv_sec * 1_000_000_000 + t.tv_usec * 1000;
    Ok((
        ns(usage.ru_utime) + ns(usage.ru_stime),
        usage.ru_maxrss * 1024,
    ))
}

fn create() -> Result<Os> {
    Ok(Os::create_lite(os::Create {
        programs: vec![os::javascript([].into()), os::fs(), os::sh(), os::python()],
        files: vec![("/work/input.json".into(), b"[31,11]".to_vec())],
        ..Default::default()
    })?)
}

fn reader(view: &os::View) -> Result<os::View> {
    Ok(view.scope(os::Scope {
        permissions: Some(Permissions {
            net: vec![],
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
    let worker = os.scope(os::Scope {
        programs: Some(
            ["fs", "sh", "jq", "sort", "cat", "py"]
                .map(String::from)
                .into(),
        ),
        ..Default::default()
    })?;
    let sorted = worker
        .sh
        .exec("jq -r '.[]' < input.json | sort -n > numbers")?;
    assert_eq!(sorted.exit_code, 0);
    assert_eq!(sorted.stdout, b"");
    assert_eq!(sorted.stderr, b"");
    assert_eq!(worker.fs.read_file(b"numbers", None)?, b"11\n31\n");
    let result = worker.py().exec(os::python::Exec {
        source: "total = sum(map(int, open('numbers').read().splitlines()))
with open('log', 'a') as f:
    f.write(str(total))",
        ..Default::default()
    })?;
    assert_eq!(result.code, 0);
    assert_eq!(result.stdout, "");
    assert_eq!(result.stderr, "");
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
    for source in ["open('log', 'a').write('X')", "open('/etc/hosts').read()"] {
        let result = reader.py().exec(os::python::Exec {
            source,
            ..Default::default()
        })?;
        assert_ne!(result.code, 0);
        assert!(result.stderr.contains("PermissionError"));
    }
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
