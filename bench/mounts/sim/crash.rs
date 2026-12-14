// Included by Nanocode's workspace_crash simulation at 3bd6e6f9.
fn mounted_crash(inner: Arc<MemStore>, contents: &Contents, planned: u8) -> Result<(), String> {
    use zembed::os::mount::{Error, Op, Request};

    let mut rng = Rng::derive(u64::from(planned), "mounted_crash");
    let dying = Dying::new(inner.clone(), None);
    let probe = crate::mounts::Probe::new(dying.clone(), KEY, CAPS)?;
    let owner = probe.owner()?;
    let first = owner.mount().map_err(|error| error.to_string())?;
    let files = one(open(dying.clone()), &mut rng)??;
    let base = files.manifest().version();
    // The upstream comparison removes the summary from its copy, not from the store.
    let mut expected = one(readable(files), &mut rng)??;
    let summary = keyed(SUMMARY);
    assert!(expected.contains_key(&summary));
    assert_eq!(expected.len(), contents.len() + 1);
    for (path, bytes) in &expected {
        if path != &summary {
            assert_eq!(contents.get(path), Some(bytes));
        }
        let read = Request {
            id: format!("crash-read-{path}"),
            path: format!("/{path}"),
            op: Op::Read,
            bytes: Vec::new(),
            expected_revision: None,
        };
        let reply = first
            .execute(&read)
            .map_err(|e| format!("read {path}: {e}"))?;
        assert_eq!(&reply.bytes, bytes, "mounted read of {path}");
        assert_eq!(u64::from(reply.revision), base);
    }

    let batch = ["prefix", "cut", "suffix"].map(|name| Request {
        id: format!("crash-{name}"),
        path: absolute(&format!("mounted-{name}")),
        op: Op::Append,
        bytes: name.as_bytes().to_vec(),
        expected_revision: None,
    });
    dying.plan(2, planned);
    let before = probe.appends()?;
    assert_eq!(before, 2 * expected.len() as u64);
    assert_eq!(first.bulk(&batch), Err(Error::Uncertain));
    assert_eq!(dying.fired.load(Ordering::SeqCst), planned);
    assert_eq!(dying.commits.load(Ordering::SeqCst), 2);
    // Only the prefix has a receipt. The cut leaves its intent in the journal.
    assert_eq!(probe.appends()?, before + 3);
    expected.insert(keyed("mounted-prefix"), b"prefix".to_vec());
    if planned == PLAN_AFTER {
        expected.insert(keyed("mounted-cut"), b"cut".to_vec());
    }
    let fresh = Dying::new(inner, None);
    let files = one(open(fresh.clone()), &mut rng)??;
    assert_eq!(one(readable(files), &mut rng)??, expected);
    let peer = probe.os(fresh.clone())?;
    let next = peer.mount().map_err(|error| error.to_string())?;
    assert_eq!(first.execute(&batch[0]), Err(Error::Fenced));
    assert_eq!(next.execute(&batch[1]), Err(Error::Uncertain));
    drop(peer);
    drop(owner);
    let probe = probe.reopen()?;
    let recovered = probe.os(fresh.clone())?;
    let next = recovered.mount().map_err(|error| error.to_string())?;
    let receipt = next.execute(&batch[0]).map_err(|e| e.to_string())?;
    assert_eq!(receipt.bytes, b"prefix");
    assert_eq!(u64::from(receipt.revision), base + 1);
    assert_eq!(next.bulk(&batch), Err(Error::Uncertain));
    assert_eq!(next.execute(&batch[1]), Err(Error::Uncertain));
    assert_eq!(next.execute(&batch[2]), Err(Error::Uncertain));
    assert_eq!(probe.appends()?, before + 3);
    assert_eq!(fresh.commits.load(Ordering::SeqCst), 0);
    let files = one(open(fresh), &mut rng)??;
    assert_eq!(one(readable(files), &mut rng)??, expected);
    drop(recovered);
    probe.report(&format!(" plan={planned}"))
}
