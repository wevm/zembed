//! Transfer a pipeline, script or trusted manual cell through stdio or in memory on bare Wasm.
#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
use std::io::{self, Read, Write};
use zembed::{
    Call, Event, Os, Output, json,
    recovery::{
        CheckpointCell, Claim, Error, Exchange, Job, MemoryStore, Options, Phase, RecordEffect,
        Scope, Spawn, SpawnScript, Status, Store,
    },
};

const PYTHON: SpawnScript<'static> = SpawnScript {
    id: "copy",
    name: "python",
    source: b"x = 40\nprint(x + 2)",
};
const SH: SpawnScript<'static> = SpawnScript {
    id: "copy",
    name: "sh",
    source: b"printf hi | cat",
};

fn check_call(cell: &zembed::Cell) -> Result<(), Error> {
    if cell.state().pending
        != [Call::Tool {
            id: 1,
            tool: "append".into(),
            input: json!("B"),
            omitted: false,
        }]
    {
        return Err(Error::Invalid);
    }
    Ok(())
}

fn create_js(record: bool) -> Result<Vec<u8>, Error> {
    let os = Os::new().map_err(|_| Error::Invalid)?;
    let mut cell = os
        .js
        .spawn("text(await tools.append('B'))")
        .map_err(|_| Error::Invalid)?;
    check_call(&cell)?;
    let snapshot = cell.snapshot().map_err(|_| Error::NotCheckpointable)?;
    let request = CheckpointCell {
        id: "copy",
        call: 1,
        tool: "append",
        snapshot: &snapshot,
        arguments: b"\"B\"",
    };
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(
        &store,
        Options {
            grants: 16,
            ..Options::default()
        },
    )?;
    machine.checkpoint_cell(request)?;
    assert_eq!(
        machine.accept_effect(CheckpointCell {
            arguments: b"\"C\"",
            ..request
        }),
        Err(Error::PermissionDenied)
    );
    machine.accept_effect(request)?;
    // Only a fresh acceptance permits the host to append once.
    if record {
        let mut reply = String::from("A");
        reply.push('B');
        machine.record_effect(RecordEffect {
            id: request.id,
            call: request.call,
            reply: reply.as_bytes(),
        })?;
    }
    Ok(store.load(machine.id())?.ok_or(Error::NotFound)?.bytes)
}

fn resume_js(bytes: &[u8]) -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 16,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, bytes)? else {
        return Err(Error::OwnershipLost);
    };
    let mut machine = Os::restore_stored(&store, options, Claim::Takeover)?;
    let saved = machine.get_cell("copy")?;
    if saved.call != 1 || saved.tool != "append" || saved.arguments != b"\"B\"" || saved.fuel != 1 {
        return Err(Error::Invalid);
    }
    match saved.phase {
        Phase::Uncertain => return Ok(b"uncertain".to_vec()),
        Phase::Intent => return Err(Error::Invalid),
        Phase::Recorded => {}
    }
    let os = Os::new().map_err(|_| Error::Invalid)?;
    let mut cell = os.js.restore(&saved.snapshot).map_err(|_| Error::Invalid)?;
    check_call(&cell)?;
    let reply = String::from_utf8(saved.reply).map_err(|_| Error::Invalid)?;
    let state = cell
        .resolve(saved.call, reply)
        .map_err(|_| Error::Invalid)?;
    let [Event::Output(Output::Text(text))] = state.events.as_slice() else {
        return Err(Error::Invalid);
    };
    assert_eq!(state.status, zembed::Status::Done);
    Ok(text.as_bytes().to_vec())
}

fn create_script(script: SpawnScript<'_>, grants: u32) -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants,
        ..Options::default()
    };
    let mut machine = Os::create_stored(&store, options)?;
    assert_eq!(
        machine.spawn_script(SpawnScript {
            source: if grants == 4 {
                b"import os"
            } else {
                b"cat /work/input"
            },
            ..script
        }),
        Err(Error::NotCheckpointable)
    );
    machine.spawn_script(script)?;
    machine.step()?;
    let mut child = machine.fork(Options {
        id: "limited",
        fuel: 1,
        ..options
    })?;
    assert_eq!(child.wait(script.id)?.status, Status::Limited);
    machine.suspend()?;
    Ok(store.load(machine.id())?.ok_or(Error::NotFound)?.bytes)
}

fn create() -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(
        &store,
        Options {
            grants: 3,
            ..Options::default()
        },
    )?;
    machine.spawn(Spawn {
        id: "copy",
        name: "pipe",
        stdin: b"AB",
    })?;
    // Release while the downstream cat still owes the second byte.
    for _ in 0..5 {
        machine.step()?;
    }
    assert_eq!(machine.get_job("copy")?.stdout, b"A");
    // The child keeps the first byte but cannot pay for the second.
    let mut child = machine.fork(Options {
        id: "child",
        fuel: 6,
        grants: 3,
    })?;
    child.scope(Scope { grants: 3, fuel: 5 })?;
    assert_eq!(
        child.wait("copy")?,
        Job {
            status: Status::Limited,
            fuel: 5,
            stdout: b"A".to_vec()
        }
    );
    machine.suspend()?;
    Ok(store.load(machine.id())?.ok_or(Error::NotFound)?.bytes)
}

fn resume(bytes: &[u8], grants: u32) -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, bytes)? else {
        return Err(Error::OwnershipLost);
    };
    let mut machine = Os::restore_stored(&store, options, Claim::Released)?;
    let job = machine.wait("copy")?;
    assert_eq!(job.status, Status::Exited);
    if grants == 3 {
        assert_eq!(job.fuel, 12);
    }
    Ok(job.stdout)
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn restrictions() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut denied = Os::create_stored(
        &store,
        Options {
            id: "denied",
            grants: 3,
            ..Options::default()
        },
    )?;
    denied.scope(Scope { grants: 0, fuel: 1 })?;
    denied.scope(Scope {
        grants: 3,
        fuel: 100,
    })?;
    assert_eq!(
        denied.spawn(Spawn {
            id: "copy",
            name: "sh",
            stdin: b""
        }),
        Err(Error::NotCheckpointable)
    );
    assert_eq!(
        denied.spawn(Spawn {
            id: "copy",
            name: "cat",
            stdin: b"AB"
        }),
        Err(Error::PermissionDenied)
    );

    let options = Options {
        id: "stale",
        ..Options::default()
    };
    let mut stale = denied.fork(options)?;
    let _owner = Os::restore_stored(&store, options, Claim::Takeover)?;
    assert_eq!(
        stale
            .fork(Options {
                id: "new",
                ..options
            })
            .err(),
        Some(Error::OwnershipLost)
    );
    assert_eq!(store.load("new")?, None);
    Ok(())
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn main() -> Result<(), Error> {
    zembed::WasmHost {
        wall_ms: || 1_700_000_000_000.0,
        monotonic_ms: || 42.0,
        seed: || 7,
    }
    .install();
    assert_eq!(resume_js(&create_js(true)?)?, b"AB");
    assert_eq!(resume_js(&create_js(false)?)?, b"uncertain");
    restrictions()?;
    let store = MemoryStore::default();
    let released = create()?;
    let options = Options {
        grants: 3,
        fuel: 5,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, &released)? else {
        return Err(Error::OwnershipLost);
    };
    assert_eq!(
        Os::restore_stored(
            &store,
            Options {
                grants: 1,
                ..options
            },
            Claim::Released
        )
        .err(),
        Some(Error::PermissionDenied)
    );
    let mut limited = Os::restore_stored(&store, options, Claim::Released)?;
    assert_eq!(
        limited.wait("copy")?,
        Job {
            status: Status::Limited,
            fuel: 5,
            stdout: b"A".to_vec()
        }
    );

    // A separate store can finish the same checkpoint without inheriting the tighter ceiling.
    assert_eq!(resume(&released, 3)?, b"AB");
    assert_eq!(resume(&create_script(PYTHON, 4)?, 4)?, b"42\n");
    assert_eq!(resume(&create_script(SH, 8)?, 8)?, b"hi");
    Ok(())
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
fn main() -> io::Result<()> {
    let read_head = || -> io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        io::stdin().take(18 << 10).read_to_end(&mut bytes)?;
        Ok(bytes)
    };
    let output = match std::env::args().nth(1).as_deref() {
        Some("create") => create(),
        Some("create-js") => create_js(true),
        Some("create-lost") => create_js(false),
        Some("create-python") => create_script(PYTHON, 4),
        Some("create-sh") => create_script(SH, 8),
        Some("resume") => resume(&read_head()?, 3),
        Some("resume-js" | "resume-lost") => resume_js(&read_head()?),
        Some("resume-python") => resume(&read_head()?, 4),
        Some("resume-sh") => resume(&read_head()?, 8),
        _ => Err(Error::Invalid),
    };
    io::stdout().write_all(&output.map_err(io::Error::other)?)
}
