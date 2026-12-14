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

async fn mounted_finish(
    mounts: crate::mounts::Probe,
    stack: &Stack,
    seed: u64,
    store: &Arc<Crashing>,
    hand: &Arc<Hand>,
) -> Result<(), String> {
    let path = "file";
    let read = |id: &str| mounted_read(id.into(), path);
    let first = read("first");
    let owner = mounts.owner()?;
    let session = owner.mount().map_err(|error| error.to_string())?;
    stack.files.write(first.path.as_bytes(), b"A").await?;
    let saved = session.execute(&first).map_err(|error| error.to_string())?;
    assert_eq!(saved.bytes, b"A");
    stack.files.write(first.path.as_bytes(), b"B").await?;
    assert_eq!(holds(&stack.files, path).await?, Some(b"B".to_vec()));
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
    drop(owner);

    // WorkspaceFs caches its manifest and blobs. Only a reopened worker sees the external put.
    assert_eq!(holds(&stack.files, path).await?, Some(b"B".to_vec()));
    let reopened = open(seed, store, hand)?;
    assert_eq!(holds(&reopened.files, path).await?, Some(b"X".to_vec()));
    reopened.files.write(first.path.as_bytes(), b"Y").await?;

    let mounts = mounts.reopen()?;
    let owner = mounts.owner()?;
    let session = owner.mount().map_err(|error| error.to_string())?;
    let before = mounts.appends()?;
    assert_eq!(session.execute(&first), Ok(saved));
    assert_eq!(session.execute(&replace), Ok(written.clone()));
    assert_eq!(mounts.appends()?, before);
    let fresh = session
        .execute(&read("fresh"))
        .map_err(|error| error.to_string())?;
    assert_eq!(fresh.bytes, b"Y");
    assert!(fresh.revision > written.revision);
    assert_eq!(mounts.appends()?, before + 2);
    mounts.report("")
}
