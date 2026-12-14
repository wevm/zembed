// Included by Nanocode's workspace_stack simulation at 3bd6e6f9.
use nanocode_workspace_fs::{Entry, SqlStore};

// The supervisor keeps stdin open across a cut. Never continue on EOF.
fn loss_pause(marker: &[u8]) -> std::io::Result<u8> {
    use std::io::{Read, Write};

    let mut out = std::io::stdout().lock();
    out.write_all(marker)?;
    out.flush()?;
    let mut ack = [0];
    std::io::stdin().read_exact(&mut ack)?;
    Ok(ack[0])
}

fn loss_cut() -> ! {
    let _ = loss_pause(b"CUT\n");
    std::process::exit(1);
}

// Only the SDK writes through this counter. The runtime uses the same SQL store directly.
struct LossStore {
    sql: Arc<SqlStore>,
    commits: AtomicU8,
    pending: bool,
    block_claim: Option<PathBuf>,
}

impl Store for LossStore {
    fn load<'a>(&'a self, workspace: &'a str) -> StoreFuture<'a, Result<Manifest, Failure>> {
        self.sql.load(workspace)
    }

    fn commit<'a>(
        &'a self,
        workspace: &'a str,
        batch: &'a Batch,
    ) -> StoreFuture<'a, Result<u64, Failure>> {
        Box::pin(async move {
            assert_eq!(workspace, STORE_KEY);
            assert_eq!(self.commits.fetch_add(1, Ordering::SeqCst), 0);
            let revision = self.sql.commit(workspace, batch).await?;
            assert_eq!(revision, 3);
            if self.pending {
                loss_cut();
            }
            // Fail the local claim rename path after the gate store records the reply.
            if let Some(path) = &self.block_claim {
                std::fs::create_dir(path).map_err(|e| Failure::Backend(e.to_string()))?;
            }
            Ok(revision)
        })
    }

    fn blob<'a>(&'a self, digest: &'a Digest) -> StoreFuture<'a, Result<Blob, Failure>> {
        self.sql.blob(digest)
    }
}

fn loss_file(sql: &SqlStore, revision: u64, bytes: &[u8]) -> Result<(), String> {
    let head = block_on(sql.load(STORE_KEY)).map_err(|e| e.to_string())?;
    assert_eq!(head.version(), revision);
    let Some(Entry::File { digest, size, .. }) = head.get("w/file") else {
        return Err("missing w/file".into());
    };
    assert_eq!(*size, bytes.len() as u64);
    assert_eq!(*digest, Digest::of(bytes));
    let blob = block_on(sql.blob(digest)).map_err(|e| e.to_string())?;
    assert_eq!(&blob.bytes()[..], bytes);
    Ok(())
}

pub(crate) fn loss(mode: &str) -> Result<(), String> {
    use crate::mounts::{GRANTS, Subtree};
    use nanocode_store_sqlite::{Sqlite, Synchronous};
    use zembed::os::mount::Binding;

    let (case, reopen) = match mode {
        "receipt" | "pending" | "ack" | "live" => (mode, false),
        "takeover" => ("live", true),
        "recover-ack" => ("ack", true),
        "recover-receipt" => ("receipt", true),
        "recover-pending" => ("pending", true),
        _ => return Err(format!("unknown loss mode: {mode}")),
    };
    let dir = PathBuf::from(std::env::var_os("MOUNT_RUN").ok_or("missing MOUNT_RUN")?).join(case);
    let owner = dir.join("owner");
    if mode == "recover-ack" {
        std::fs::remove_dir(owner.join("pending")).map_err(|e| e.to_string())?;
    }
    if !reopen {
        std::fs::create_dir(&dir).map_err(|e| e.to_string())?;
        std::fs::create_dir(&owner).map_err(|e| e.to_string())?;
    }
    let db = Sqlite::open(&dir.join("workspace.sqlite"), Synchronous::Full)
        .map_err(|e| e.to_string())?;
    let schema = if reopen {
        block_on(SqlStore::check(&db))
    } else {
        block_on(SqlStore::migrate(&db))
    }
    .map_err(|e| e.to_string())?;
    let sql = Arc::new(SqlStore::open(Arc::new(db), &schema));
    let mut home = zembed_nanocode::sqlite::Home::open(&dir).map_err(|e| e.to_string())?;
    let binding = Binding {
        tenant: "sim".into(),
        provider: "nanocode".into(),
        workspace: STORE_KEY.into(),
        incarnation: "subtree-w".into(),
    };
    let worker = |store: Arc<dyn Store>| {
        zembed_nanocode::Workspace::new(store, binding.clone(), CAPS, GRANTS, owner.clone())
            .with_gates(home.store())
    };
    let store = Arc::new(LossStore {
        sql: sql.clone(),
        commits: AtomicU8::new(0),
        pending: mode == "pending",
        block_claim: (mode == "ack").then(|| owner.join("pending")),
    });
    let subtree = Subtree(worker(store.clone()));
    if !reopen {
        subtree.0.provision().map_err(|e| e.to_string())?;
    }
    loss_run(
        mode,
        &store,
        subtree,
        &owner,
        home.store().as_ref(),
        worker(sql),
    )?;
    home.close().map_err(|e| e.to_string())
}

fn loss_mount(subtree: crate::mounts::Subtree) -> Result<zembed::Os, String> {
    use zembed::os::{
        self,
        mount::{Mount, Worker},
    };

    zembed::Os::create_lite(os::Create {
        programs: vec![os::fs()],
        mount: Some(Mount {
            binding: subtree.binding(),
            grants: crate::mounts::GRANTS,
            worker: Arc::new(subtree),
        }),
        ..os::Create::default()
    })
    .map_err(|e| e.to_string())
}

fn loss_head(
    owner: &std::path::Path,
    gates: &dyn nanocode_gatelog::GateStore,
) -> Result<nanocode_gatelog::Head, String> {
    let file = std::fs::File::open(owner.join("claim")).map_err(|e| e.to_string())?;
    let claim: Value = serde_json::from_reader(file).map_err(|e| e.to_string())?;
    let name = claim.pointer("/gates/session").and_then(Value::as_str);
    let session = nanocode_gatelog::Session::new(name.ok_or("missing gate session")?);
    block_on(gates.tip(&session))
        .map_err(|e| e.to_string())?
        .map(|tip| tip.head)
        .ok_or_else(|| "missing gate head".to_string())
}

fn loss_run(
    mode: &str,
    store: &LossStore,
    subtree: crate::mounts::Subtree,
    owner: &std::path::Path,
    gates: &dyn nanocode_gatelog::GateStore,
    worker: zembed_nanocode::Workspace,
) -> Result<(), String> {
    let starts = Cell::new(0_u32);
    let mut handoff = worker.handoff(|| {
        starts.set(starts.get() + 1);
        runtime(store.sql.clone())
    });
    if !mode.starts_with("recover-") {
        let read = |files: &Workspace| block_on(files.read(b"/w/file"));
        assert_eq!(loss_head(owner, gates)?.last, 0);
        if mode != "takeover" {
            handoff
                .run(|files| block_on(files.write(b"/w/file", b"B")))
                .map_err(|e| e.to_string())??;
            assert_eq!(handoff.run(read), Ok(Ok(Some(b"B".to_vec()))));
        }
        // The runtime commits mkdir /w and then the file, once each.
        loss_file(&store.sql, 2, b"B")?;
        if mode == "live" {
            assert_eq!(starts.get(), 1);
            assert_eq!(loss_pause(b"LIVE\n").map_err(|e| e.to_string())?, b'X');
            assert_eq!(handoff.run(read), Ok(Ok(Some(b"X".to_vec()))));
            handoff
                .run(|files| block_on(files.write(b"/w/file", b"Y")))
                .map_err(|e| e.to_string())??;
            assert_eq!(starts.get(), 2);
            assert_eq!(loss_head(owner, gates)?.last, 2);
            return loss_file(&store.sql, 4, b"Y");
        }
    }
    loss_effect(mode, store, subtree, owner, gates, &mut handoff)
}

fn loss_effect(
    mode: &str,
    store: &LossStore,
    subtree: crate::mounts::Subtree,
    owner: &std::path::Path,
    gates: &dyn nanocode_gatelog::GateStore,
    handoff: &mut zembed_nanocode::Handoff<Workspace, impl FnMut() -> Result<Workspace, String>>,
) -> Result<(), String> {
    use zembed::os::mount::{Error, Op, Reply, Request};

    let head = || loss_head(owner, gates);
    let read = |files: &Workspace| block_on(files.read(b"/w/file"));
    let recover = mode.starts_with("recover-");
    let pending = mode == "recover-pending";
    let before = head()?;
    if recover {
        assert_eq!(before.last, if pending { 1 } else { 2 });
        loss_file(&store.sql, 3, b"X")?;
        if mode == "recover-ack" {
            assert_eq!(handoff.run(read), Err(Error::Uncertain));
        }
    }
    let os = loss_mount(subtree)?;
    let mount = os.mount().map_err(|e| e.to_string())?;
    let result = mount.execute(&Request {
        id: "replace".into(),
        path: "/w/file".into(),
        op: Op::Replace,
        bytes: b"X".to_vec(),
        expected_revision: Some(2),
    });
    let written = Ok(Reply {
        bytes: b"X".to_vec(),
        revision: 3,
    });
    if !recover {
        if mode == "ack" {
            assert_eq!(result, Err(Error::Uncertain));
        } else {
            assert!(matches!(mode, "receipt" | "takeover"));
            assert_eq!(result, written);
        }
        assert_eq!(head()?.last, 2);
        assert_eq!(store.commits.load(Ordering::SeqCst), 1);
        if mode == "takeover" {
            return loss_file(&store.sql, 3, b"X");
        }
        loss_cut();
    }
    assert_eq!(head()?, before);
    if pending {
        assert_eq!(result, Err(Error::Uncertain));
        assert_eq!(handoff.run(read), Err(Error::Uncertain));
        assert_eq!(head()?, before);
    } else {
        assert_eq!(result, written);
        let fresh = mounted_read("fresh".into(), "file");
        assert_eq!(mount.execute(&fresh), written);
        let after = head()?;
        assert_eq!(after.last, before.last + 2);
        assert_eq!(handoff.run(read), Ok(Ok(Some(b"X".to_vec()))));
        assert_eq!(head()?, after);
    }
    assert_eq!(store.commits.load(Ordering::SeqCst), 0);
    loss_file(&store.sql, 3, b"X")
}
