//! Transfer a pipeline, script or trusted manual cell through stdio or in memory on bare Wasm.
#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
use std::io::{self, Read, Write};
use zembed::{
    Call, Event, Os, Output, json,
    recovery::{
        AcceptPythonFile, AdvanceBatch, BatchCall, BatchReply, CheckpointBatch, CheckpointCell,
        Claim, Error, Exchange, Job, Machine, MemoryStore, Options, Phase, PythonFileKind,
        PythonFilePhase, PythonFileStatus, RecordEffect, RecordPythonFile, RecordReply, Scope,
        Spawn, SpawnPythonFiles, SpawnScript, Status, Store,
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

// Illustrative trusted token. A host binds the tenant, workspace, source and revision per run.
const BINDING: [u8; 32] = [
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23, 24, 25, 26,
    27, 28, 29, 30, 31, 32,
];

#[derive(Clone, Copy, PartialEq)]
enum Cut {
    Intent,
    Accepted,
    Recorded,
}

fn approve_read(machine: &mut Machine<'_>, record: bool) -> Result<(), Error> {
    let file = machine.get_python_file("copy")?.ok_or(Error::NotFound)?;
    if file.phase != PythonFilePhase::Intent
        || file.binding != BINDING
        || file.call != 1
        || file.kind != PythonFileKind::Read
        || file.path != "log"
        || !file.data.is_empty()
    {
        return Err(Error::PermissionDenied);
    }
    machine.accept_python_file(AcceptPythonFile {
        id: "copy",
        binding: BINDING,
        call: file.call,
        kind: file.kind,
        path: &file.path,
        data: &file.data,
    })?;
    if record {
        machine.record_python_file(RecordPythonFile {
            id: "copy",
            binding: BINDING,
            call: file.call,
            status: PythonFileStatus::Ok,
            data: b"AB",
        })?;
    }
    Ok(())
}

fn checkpoint_file(store: &MemoryStore, cut: Cut) -> Result<Machine<'_>, Error> {
    let mut machine = Os::create_stored(
        store,
        Options {
            grants: 20,
            ..Options::default()
        },
    )?;
    machine.spawn_python_files(SpawnPythonFiles {
        id: "copy",
        binding: BINDING,
        read: true,
        write: false,
        source: "print(open('log').read())",
    })?;
    assert_eq!(machine.wait("copy"), Err(Error::Busy));
    if cut != Cut::Intent {
        approve_read(&mut machine, cut == Cut::Recorded)?;
    }
    Ok(machine)
}

fn resume_file(bytes: &[u8], cut: Cut) -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 20,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, bytes)? else {
        return Err(Error::OwnershipLost);
    };
    let mut machine = Os::restore_stored(&store, options, Claim::Takeover)?;
    if cut != Cut::Intent && machine.get_python_file("copy")?.is_some() {
        return Err(Error::Invalid);
    }
    match cut {
        Cut::Intent => approve_read(&mut machine, true)?,
        Cut::Accepted => {
            if machine.get_job("copy")?.status != Status::Failed {
                return Err(Error::Invalid);
            }
            return Ok(b"failed".to_vec());
        }
        Cut::Recorded => {}
    }
    let job = machine.wait("copy")?;
    if job.status != Status::Exited {
        return Err(Error::Invalid);
    }
    Ok(job.stdout)
}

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

// Match specs/core/005-store/dst/order.ts. The edit remains a proposal, never a dispatch.
const ORDER: &str = "
  const tasks = [tools.next(0), tools.next(0), tools.next(0)]
  let order = ''
  for (const task of tasks) task.then(v => { order += v })
  const winner = await Promise.race(tasks)
  const values = await Promise.all(tasks)
  await tools.edit(winner + '/' + order + '/' + values.join(''))
";

fn next(id: u32) -> Call {
    Call::Tool {
        id,
        tool: "next".into(),
        input: json!(0),
        omitted: false,
    }
}

fn deliver(
    machine: &mut Machine<'_>,
    cell: &mut zembed::Cell,
    replies: &[BatchReply],
) -> Result<(), Error> {
    for receipt in replies {
        let reply = std::str::from_utf8(&receipt.reply).map_err(|_| Error::Invalid)?;
        cell.resolve(receipt.call, reply)
            .map_err(|_| Error::Invalid)?;
        machine.advance_batch(AdvanceBatch {
            id: "copy",
            call: receipt.call,
            snapshot: &cell.snapshot().map_err(|_| Error::NotCheckpointable)?,
        })?;
    }
    Ok(())
}

fn create_order(order: &str, cursor: &str) -> Result<Vec<u8>, Error> {
    if !matches!(order, "ABC" | "ACB" | "BAC" | "BCA" | "CAB" | "CBA") {
        return Err(Error::Invalid);
    }
    let cursor = match cursor {
        "0" => 0,
        "1" => 1,
        "2" => 2,
        _ => return Err(Error::Invalid),
    };
    let os = Os::new().map_err(|_| Error::Invalid)?;
    let mut cell = os.js.spawn(ORDER).map_err(|_| Error::Invalid)?;
    if cell.state().pending != [1, 2, 3].map(next) {
        return Err(Error::Invalid);
    }
    let request = CheckpointBatch {
        id: "copy",
        calls: &[1, 2, 3].map(|call| BatchCall {
            call,
            tool: "next",
            arguments: b"0",
        }),
        snapshot: &cell.snapshot().map_err(|_| Error::NotCheckpointable)?,
    };
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(
        &store,
        Options {
            grants: 16,
            ..Options::default()
        },
    )?;
    machine.checkpoint_batch(request)?;
    machine.accept_batch(request)?;
    for value in order.bytes() {
        machine.record_reply(RecordReply {
            id: request.id,
            call: u32::from(value - b'A') + 1,
            reply: &[value],
        })?;
    }
    let saved = machine.get_batch(request.id)?;
    deliver(
        &mut machine,
        &mut cell,
        saved.replies.get(..cursor).ok_or(Error::Invalid)?,
    )?;
    Ok(store.load(machine.id())?.ok_or(Error::NotFound)?.bytes)
}

fn resume_order(bytes: &[u8]) -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 16,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, bytes)? else {
        return Err(Error::OwnershipLost);
    };
    let mut machine = Os::restore_stored(&store, options, Claim::Takeover)?;
    let saved = machine.get_batch("copy")?;
    if saved.phase != Phase::Recorded
        || saved.fuel != 3
        || saved.calls.len() != 3
        || saved
            .calls
            .iter()
            .zip(1..=3)
            .any(|(c, id)| c.call != id || c.tool != "next" || c.arguments != b"0")
    {
        return Err(Error::Invalid);
    }
    let os = Os::new().map_err(|_| Error::Invalid)?;
    let mut cell = os.js.restore(&saved.snapshot).map_err(|_| Error::Invalid)?;
    let suffix = saved
        .replies
        .get(saved.cursor as usize..)
        .ok_or(Error::Invalid)?;
    let pending = &cell.state().pending;
    if pending.len() != suffix.len() || !suffix.iter().all(|r| pending.contains(&next(r.call))) {
        return Err(Error::Invalid);
    }
    deliver(&mut machine, &mut cell, suffix)?;
    let [
        Call::Tool {
            id: 4,
            tool,
            input,
            omitted: false,
        },
    ] = cell.state().pending.as_slice()
    else {
        return Err(Error::Invalid);
    };
    if tool != "edit" {
        return Err(Error::Invalid);
    }
    Ok(input.as_str().ok_or(Error::Invalid)?.as_bytes().to_vec())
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
    for cut in [Cut::Intent, Cut::Accepted, Cut::Recorded] {
        let store = MemoryStore::default();
        let machine = checkpoint_file(&store, cut)?;
        let head = store.load(machine.id())?.ok_or(Error::NotFound)?;
        let expected: &[u8] = if cut == Cut::Accepted {
            b"failed"
        } else {
            b"AB\n"
        };
        assert_eq!(resume_file(&head.bytes, cut)?, expected);
    }
    assert_eq!(resume_js(&create_js(true)?)?, b"AB");
    assert_eq!(resume_js(&create_js(false)?)?, b"uncertain");
    assert_eq!(resume_order(&create_order("CBA", "1")?)?, b"C/CBA/ABC");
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
fn crash_file(cut: Cut) -> io::Result<()> {
    let store = MemoryStore::default();
    let machine = checkpoint_file(&store, cut).map_err(io::Error::other)?;
    let head = store
        .load(machine.id())
        .map_err(io::Error::other)?
        .ok_or_else(|| io::Error::other(Error::NotFound))?;
    // Keep the live owner and its store in scope until the controller kills this process.
    write_and_wait(&head.bytes)
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
fn write_and_wait(output: &[u8]) -> io::Result<()> {
    let len = u32::try_from(output.len()).map_err(io::Error::other)?;
    let mut stdout = io::stdout().lock();
    stdout.write_all(&len.to_le_bytes())?;
    stdout.write_all(output)?;
    stdout.flush()?;
    io::stdin().read_exact(&mut [0])
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
fn main() -> io::Result<()> {
    let read_head = || -> io::Result<Vec<u8>> {
        let mut bytes = Vec::new();
        io::stdin().take(28 << 10).read_to_end(&mut bytes)?;
        Ok(bytes)
    };
    let mut args = std::env::args().skip(1);
    let command = args.next();
    let output = match command.as_deref() {
        Some("create") => create(),
        Some("crash-file") => return crash_file(Cut::Intent),
        Some("crash-accepted") => return crash_file(Cut::Accepted),
        Some("crash-recorded") => return crash_file(Cut::Recorded),
        Some("resume-file") => resume_file(&read_head()?, Cut::Intent),
        Some("resume-accepted") => resume_file(&read_head()?, Cut::Accepted),
        Some("resume-recorded") => resume_file(&read_head()?, Cut::Recorded),
        Some("create-order" | "crash-order") => match (args.next(), args.next(), args.next()) {
            (Some(order), Some(cursor), None) => create_order(&order, &cursor),
            _ => Err(Error::Invalid),
        },
        Some("create-js") => create_js(true),
        Some("create-lost") => create_js(false),
        Some("create-python") => create_script(PYTHON, 4),
        Some("create-sh") => create_script(SH, 8),
        Some("resume") => resume(&read_head()?, 3),
        Some("resume-order") => resume_order(&read_head()?),
        Some("resume-js" | "resume-lost") => resume_js(&read_head()?),
        Some("resume-python") => resume(&read_head()?, 4),
        Some("resume-sh") => resume(&read_head()?, 8),
        _ => Err(Error::Invalid),
    };
    let output = output.map_err(io::Error::other)?;
    if command.as_deref() == Some("crash-order") {
        return write_and_wait(&output);
    }
    io::stdout().write_all(&output)
}
