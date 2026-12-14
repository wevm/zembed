// Included by Nanocode's workspace_stack simulation at 3bd6e6f9.
use zembed::os::mount::{Error, Op, Request};

fn mounted_read(id: String, path: &str) -> Request {
    Request {
        id,
        path: absolute(path),
        op: Op::Read,
        bytes: Vec::new(),
        expected_revision: None,
    }
}

fn mounted_step(
    mounts: &crate::mounts::Probe,
    op: u64,
    model: &BTreeMap<String, Vec<u8>>,
) -> Result<(), String> {
    let owner = mounts.owner()?;
    let session = owner
        .mount()
        .map_err(|error| format!("op {op}: mount: {error}"))?;
    for (index, path) in FILES.iter().copied().enumerate() {
        // A saved read from a previous step would hide a write or deletion.
        let request = mounted_read(format!("stack-{op}-{index}"), path);
        let held = match session.execute(&request) {
            Ok(reply) => Some(reply.bytes),
            Err(Error::NotFound) => None,
            Err(error) => return Err(format!("op {op}: mounted read {path}: {error}")),
        };
        let expected = model.get(path);
        if held.as_ref() != expected {
            return Err(format!(
                "op {op}: mount {path} holds {}, the model holds {}",
                shown(held.as_deref()),
                shown(expected.map(Vec::as_slice))
            ));
        }
    }
    Ok(())
}

fn mounted_finish(
    mounts: crate::mounts::Probe,
    seed: u64,
    store: &Arc<Crashing>,
    hand: &Arc<Hand>,
) -> Result<(), String> {
    let mut worker = mounts
        .worker(store.clone())
        .handoff(|| open(seed, store, hand));
    let path = "file";
    let read = |id: &str| mounted_read(id.into(), path);
    let first = read("first");
    let write =
        |stack: &Stack, data: &[u8]| block_on(stack.files.write(first.path.as_bytes(), data));
    let observe = |stack: &Stack| block_on(holds(&stack.files, path));
    worker
        .run(|s| write(s, b"A"))
        .map_err(|e| e.to_string())??;
    let owner = mounts.owner()?;
    let session = owner.mount().map_err(|error| error.to_string())?;
    let saved = session.execute(&first).map_err(|error| error.to_string())?;
    assert_eq!(saved.bytes, b"A");
    worker
        .run(|s| write(s, b"B"))
        .map_err(|e| e.to_string())??;
    assert_eq!(
        worker.run(observe).map_err(|e| e.to_string())??,
        Some(b"B".to_vec())
    );
    assert_eq!(session.execute(&first), Err(Error::Fenced));
    let session = owner.mount().map_err(|e| e.to_string())?;
    let stale = Request {
        op: Op::Replace,
        expected_revision: Some(saved.revision),
        bytes: b"X".to_vec(),
        ..read("stale")
    };
    assert_eq!(session.execute(&stale), Err(Error::Conflict));
    let current = session
        .execute(&read("current"))
        .map_err(|error| error.to_string())?;
    assert_eq!(current.bytes, b"B");
    assert!(current.revision > saved.revision);
    let replace = Request {
        id: "replace".into(),
        expected_revision: Some(current.revision),
        ..stale
    };
    let written = session
        .execute(&replace)
        .map_err(|error| error.to_string())?;
    assert_eq!(written.bytes, b"X");
    assert_eq!(written.revision, current.revision + 1);
    assert_eq!(
        worker.run(observe).map_err(|e| e.to_string())??,
        Some(b"X".to_vec())
    );
    assert_eq!(session.execute(&replace), Err(Error::Fenced));
    worker
        .run(|s| write(s, b"Y"))
        .map_err(|e| e.to_string())??;
    drop(worker);
    drop(owner);
    mounted_replay(mounts, (first, saved), (replace, written))
}

fn mounted_replay(
    mounts: crate::mounts::Probe,
    (first, saved): (Request, zembed::os::mount::Reply),
    (replace, written): (Request, zembed::os::mount::Reply),
) -> Result<(), String> {
    let mounts = mounts.reopen()?;
    let owner = mounts.owner()?;
    let session = owner.mount().map_err(|error| error.to_string())?;
    let before = mounts.appends()?;
    assert_eq!(session.execute(&first), Ok(saved));
    assert_eq!(session.execute(&replace), Ok(written.clone()));
    assert_eq!(mounts.appends()?, before);
    let fresh = session
        .execute(&mounted_read("fresh".into(), "file"))
        .map_err(|error| error.to_string())?;
    assert_eq!(fresh.bytes, b"Y");
    assert!(fresh.revision > written.revision);
    assert_eq!(mounts.appends()?, before + 2);
    drop(owner);
    mounts.report("")
}
