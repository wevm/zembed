//! Check scope inheritance and exchange restricted Node checkpoints with the other SDKs.
#[path = "authority/forks.rs"]
mod forks;
#[path = "authority/jobs.rs"]
mod jobs;
#[path = "authority/python.rs"]
mod python;

use os::{
    HostError, Scope,
    files::{Commit, Permissions},
};
use std::{
    future::Future,
    io::{self, Read, Write},
    pin::pin,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    task::{Context, Poll, Waker},
};
use zembed::{Call, Event, Grants, Limits, Os, Output, SpawnOptions, Status, json, os};

type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;

fn main() -> Result<()> {
    let args: Vec<_> = std::env::args().collect();
    if args.len() == 1 {
        jobs::run()?;
        forks::run()?;
        return Ok(());
    }
    let mut out = io::stdout().lock();
    let [_, price, fuel, ambient, network] = args.as_slice() else {
        if let [_, source] = args.as_slice() {
            return checkpoint(source, &mut out);
        }
        return Err("expected one or four sources".into());
    };
    let calls = Arc::new(AtomicU32::new(0));
    let counter = Arc::clone(&calls);
    let program = os::JavaScriptOptions::default().tool("price", move |_, _| {
        counter.fetch_add(1, Ordering::Relaxed);
        async { Ok(json!(21)) }
    });
    let owner = Os::create(
        os::Create::default()
            .programs(vec![program.into(), os::sh(), os::python()])
            .files(vec![
                ("/work/a/log".into(), b"A".to_vec()),
                ("/work/a2/log".into(), b"other".to_vec()),
            ]),
    )?;
    files(&owner, &mut out)?;
    python::check(&owner, &mut out)?;

    let grant = || Scope::default().tools(vec!["price".into()]);
    let branch = owner.fork()?;
    assert!(matches!(branch.scope(grant()), Err(HostError::Denied)));
    for name in ["js", "sh", "py"] {
        let scope = Scope {
            programs: Some(vec![name.into()]),
            ..Scope::default()
        };
        assert!(matches!(branch.scope(scope), Err(HostError::Denied)));
    }

    let view = owner.scope(grant())?;
    let result = run(view.js.exec(price.as_str()))?;
    assert_eq!(result.status, os::Outcome::Exited(0));
    assert_eq!(result.output, [Output::Text("42".into())]);
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    writeln!(out, "tool=42")?;

    let bare = view.scope(Scope::default().tools(vec![]))?;
    let denied = run(bare.js.exec(price.as_str()))?;
    assert_eq!(
        denied.status,
        os::Outcome::Failed(os::Reason::PermissionDenied)
    );
    assert_eq!(denied.output, []);
    assert_eq!(calls.load(Ordering::Relaxed), 1);
    writeln!(out, "drop=permission-denied")?;
    assert!(matches!(bare.scope(grant()), Err(HostError::Denied)));
    writeln!(out, "regain=denied")?;

    let capped = owner.scope(Scope {
        limits: os::Limits {
            fuel: Some(21_000),
            ..Default::default()
        },
        ..Default::default()
    })?;
    let child = capped.scope(Scope::default())?;
    let limited = run(child.js.exec(fuel.as_str()))?;
    assert_eq!(limited.status, os::Outcome::Limited(os::Limit::Fuel));
    assert_eq!(limited.output, []);
    writeln!(out, "fuel=limited")?;

    defaults([ambient, network], &mut out)
}

fn defaults(sources: [&str; 2], out: &mut impl Write) -> Result<()> {
    let [ambient, network] = sources;
    let fresh = Os::new()?;
    assert_eq!(fresh.capabilities().host_tools, Vec::<String>::new());
    let receipt = run(fresh.js.exec(ambient))?;
    assert_eq!(receipt.status, os::Outcome::Exited(0));
    let [Output::Text(text)] = receipt.output.as_slice() else {
        return Err("expected one ambient text".into());
    };
    assert!(!text.contains(['\r', '\n']));
    writeln!(out, "ambient={text}")?;
    let denied = run(fresh.js.exec(network))?;
    assert_eq!(
        denied.status,
        os::Outcome::Failed(os::Reason::PermissionDenied)
    );
    assert_eq!(denied.output, []);
    writeln!(out, "network=permission-denied")?;
    Ok(())
}

fn files(owner: &Os, out: &mut impl Write) -> Result<()> {
    let log = b"/work/a/log";
    let reader = owner.scope(Scope {
        permissions: Some(Permissions {
            read: vec!["/work/a".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let inherited = reader.scope(Scope::default())?;
    assert_eq!(inherited.fs.read_file(log, None)?, b"A");
    writeln!(out, "read=A")?;
    assert_eq!(reader.fs.append_file(log, b"B"), Err(HostError::Denied));
    writeln!(out, "write=denied")?;
    let empty = reader.scope(Scope {
        permissions: Some(Permissions::default()),
        ..Default::default()
    })?;
    assert_eq!(empty.fs.read_file(log, None), Err(HostError::Denied));
    writeln!(out, "empty=denied")?;
    let write = || Scope {
        permissions: Some(Permissions {
            write: vec!["/work/a".into()],
            ..Default::default()
        }),
        ..Default::default()
    };
    assert!(matches!(reader.scope(write()), Err(HostError::Denied)));
    writeln!(out, "widen=denied")?;

    let sibling = b"/work/a2/log";
    assert_eq!(owner.fs.read_file(sibling, None)?, b"other");
    assert_eq!(reader.fs.read_file(sibling, None), Err(HostError::Denied));
    writeln!(out, "sibling=denied")?;
    let writer = owner.scope(write())?;
    let commit = writer.fs.append_file(log, b"B")?;
    let current = owner.fs.read_text("/work/a/log", None)?;
    assert_eq!(
        commit,
        Commit::Committed {
            paths: [log.to_vec()],
            version: current.file.version
        }
    );
    assert_eq!(current.text, "AB");
    writeln!(out, "append=AB")?;

    assert_eq!(
        reader.sh.exec("printf X | cat >> /work/a/log"),
        Err(HostError::Denied)
    );
    writeln!(out, "shell-write=denied")?;
    assert_eq!(reader.sh.exec("cat /work/a2/log"), Err(HostError::Denied));
    writeln!(out, "shell-sibling=denied")?;
    shell(owner, out)
}

fn shell(owner: &Os, out: &mut impl Write) -> Result<()> {
    let restricted = owner.scope(Scope {
        programs: Some(["fs", "sh", "printf"].map(String::from).into()),
        ..Default::default()
    })?;
    assert_eq!(
        restricted
            .sh
            .exec("printf X >> /work/a/log; cat /work/a/log"),
        Err(HostError::Denied)
    );
    let programs = || Some(["fs", "sh", "printf", "cat"].map(String::from).into());
    assert!(matches!(
        restricted.scope(Scope {
            programs: programs(),
            ..Default::default()
        }),
        Err(HostError::Denied)
    ));
    writeln!(out, "utility=denied")?;

    let capped = owner.scope(Scope::default().fuel(1))?;
    let child = capped.scope(Scope::default())?;
    assert_eq!(child.sh.exec("printf X"), Err(HostError::Limit));
    assert!(matches!(
        child.scope(Scope::default().fuel(2)),
        Err(HostError::Limit)
    ));
    writeln!(out, "shell-fuel=limited")?;

    let pipeline = owner.scope(Scope {
        programs: programs(),
        permissions: Some(Permissions {
            read: vec!["/work/a".into()],
            write: vec!["/work/a/log".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        pipeline
            .sh
            .exec("printf C | cat >> /work/a/log; cat /work/a/log")?,
        os::shell::Output {
            stdout: b"ABC".to_vec(),
            stderr: vec![],
            exit_code: 0,
        }
    );
    writeln!(out, "pipeline=ABC")?;
    Ok(())
}

// The only host callback resolves immediately.
fn run(
    future: impl Future<Output = std::result::Result<os::Receipt, HostError>>,
) -> Result<os::Receipt> {
    let mut future = pin!(future);
    for _ in 0..16 {
        if let Poll::Ready(result) = future
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        {
            return Ok(result?);
        }
    }
    Err("execution did not finish".into())
}

fn checkpoint(source: &str, out: &mut impl Write) -> Result<()> {
    let mut input = Vec::new();
    io::stdin().take(8 << 20).read_to_end(&mut input)?;
    let mut program = os::JavaScriptOptions::default();
    program.sandbox.env = [
        ("ZEMBED_SAMPLE".into(), "green".into()),
        ("ZEMBED_OTHER".into(), "red".into()),
    ]
    .into();
    let owner = Os::with_program(program)?;
    let grants = Grants {
        env: Some(vec!["ZEMBED_SAMPLE".into()]),
        ..Default::default()
    };
    let stop = Call::Tool {
        id: 1,
        tool: "stop".into(),
        input: json!(7),
        omitted: false,
    };
    if input.is_empty() {
        let mut cell = owner.js.spawn(SpawnOptions {
            sandbox: grants,
            ..SpawnOptions::from(source)
        })?;
        let state = cell.state();
        assert_eq!(state.status, Status::Waiting);
        assert_eq!(state.pending, std::slice::from_ref(&stop));
        assert_eq!(state.events, [Event::Call(stop)]);
        out.write_all(&cell.snapshot()?)?;
        return Ok(());
    }
    for mut cell in [
        owner.js.restore(&input)?,
        owner.js.restore_scoped(&input, Limits::default(), grants)?,
    ] {
        let state = cell.state();
        assert_eq!(state.status, Status::Waiting);
        assert_eq!(state.pending, std::slice::from_ref(&stop));
        assert_eq!(state.events, []);
        let done = cell.resolve(1, json!(null))?;
        assert_eq!(done.status, Status::Done);
        assert_eq!(done.pending, []);
        let [Event::Output(Output::Text(text))] = done.events.as_slice() else {
            return Err("expected one restored text".into());
        };
        assert!(!text.contains(['\r', '\n']));
        writeln!(out, "{text}")?;
    }
    Ok(())
}
