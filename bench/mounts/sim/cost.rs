// Included by Nanocode's workspacestack.rs at 3bd6e6f9.
pub(crate) fn cost(mode: &str) -> Result<(), String> {
    use zembed::os::mount::{Op, Request};

    let (guarded, writes, count) = match mode {
        "unguarded" => (false, false, 10_000_u32),
        "guarded" => (true, false, 10_000),
        "reopen" => (false, true, 64),
        "handoff" => (true, true, 64),
        _ => return Err(format!("unknown MOUNT_COST: {mode}")),
    };
    let store: Arc<dyn Store> = Arc::new(MemStore::new());
    let probe = crate::mounts::Probe::new(store.clone(), STORE_KEY, CAPS)?;
    let owner = probe.owner()?;
    let publish = |revision: u32| -> Result<Vec<u8>, String> {
        // A runtime claim fences the last SDK session. Reclaim on both paths.
        let session = owner.mount().map_err(|e| e.to_string())?;
        let request = Request {
            id: format!("cost-{revision}"),
            path: absolute("file"),
            op: if revision == 0 {
                Op::Append
            } else {
                Op::Replace
            },
            bytes: revision.to_le_bytes().repeat(16),
            expected_revision: (revision != 0).then_some(revision),
        };
        let reply = session.execute(&request).map_err(|e| e.to_string())?;
        assert_eq!(reply.revision, revision + 1);
        assert_eq!(reply.bytes, request.bytes);
        Ok(request.bytes)
    };

    // Prime both caches with the same SDK write and one checked runtime read.
    let mut expected = publish(0)?;
    let mut manual = None;
    let worker = probe.worker(store.clone());
    let mut handoff = guarded.then(|| {
        let store = store.clone();
        worker.handoff(move || runtime(store.clone()))
    });
    for step in 0..=count {
        if writes && step != 0 {
            expected = publish(step)?;
        }
        let actual = if let Some(view) = &mut handoff {
            view.run(|files| block_on(files.read(b"/w/file")))
                .map_err(|e| e.to_string())??
        } else {
            if step == 0 || writes {
                drop(manual.take());
                manual = Some(runtime(store.clone())?);
            }
            block_on(manual.as_ref().ok_or("missing runtime")?.read(b"/w/file"))?
        };
        assert_eq!(
            actual.as_deref(),
            Some(expected.as_slice()),
            "{mode} {step}"
        );
    }
    let commits = if writes { count + 1 } else { 1 };
    assert_eq!(probe.appends()?, 2 * u64::from(commits));
    use std::io::Write;
    writeln!(
        std::io::stdout(),
        "MOUNT_COST {mode} {count} {}",
        expected.len()
    )
    .map_err(|error| error.to_string())
}
