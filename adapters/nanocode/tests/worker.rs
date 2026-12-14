//! Drive the Rust SDK against a real Nanocode store with deterministic peer commits.

use nanocode_durability_core::StoreFuture;
use nanocode_gatelog::{Fault, GateStore, MemoryGates, Session};
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Batch, Blob, Caps, Digest, Failure, Manifest, MemStore, Store};
use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use zembed::{
    Os,
    os::{
        self,
        mount::{Binding, Error, Grants, Mount, Op, Reply, Request, Worker},
    },
};
use zembed_nanocode::Workspace;

const CAPS: Caps = Caps {
    file_bytes: 1024,
    workspace_bytes: 4096,
    paths: 32,
    ops: 8,
    path_bytes: 128,
};
const GRANTS: Grants = Grants {
    read: true,
    write: true,
    remove: true,
    list: true,
    max_bytes: 1024,
};

fn binding() -> Binding {
    Binding {
        tenant: "tenant".into(),
        provider: "nanocode".into(),
        workspace: "live".into(),
        incarnation: "first".into(),
    }
}

#[derive(Default)]
struct Interleave {
    store: MemStore,
    after_blob: AtomicBool,
    peer_create: AtomicBool,
    offline: AtomicBool,
    lose_ack: AtomicBool,
    block_claim: std::sync::OnceLock<PathBuf>,
    lose_result: std::sync::OnceLock<Arc<MemoryGates>>,
    takeover: std::sync::Mutex<Option<(Arc<MemoryGates>, Session)>>,
}

impl Store for Interleave {
    fn load<'a>(&'a self, name: &'a str) -> StoreFuture<'a, Result<Manifest, Failure>> {
        if self.offline.load(Ordering::SeqCst) {
            return Box::pin(async { Err(Failure::Backend("offline".into())) });
        }
        self.store.load(name)
    }

    fn blob<'a>(&'a self, digest: &'a Digest) -> StoreFuture<'a, Result<Blob, Failure>> {
        Box::pin(async move {
            let held = self.store.blob(digest).await?;
            let takeover = self
                .takeover
                .lock()
                .unwrap_or_else(std::sync::PoisonError::into_inner)
                .take();
            if let Some((gates, session)) = takeover {
                gates
                    .claim(&session)
                    .await
                    .map_err(|_| Failure::Backend("claim".into()))?;
            }
            if self.after_blob.swap(false, Ordering::SeqCst) {
                assert_eq!(&**held.bytes(), b"A");
                let head = self.store.load("live").await?;
                let peer = Blob::new(b"AB".to_vec().into());
                let put = nanocode_workspace_fs::Op::Put {
                    path: "file".into(),
                    digest: *peer.digest(),
                    size: 2,
                    mode: 0o644,
                    mtime_ns: 1,
                };
                let change = head.apply(1, &[put], &CAPS)?;
                let batch = Batch::new(change, |_| Some(peer.clone())).map_err(Failure::Missing)?;
                assert_eq!(self.store.commit("live", &batch).await?, 2);
            }
            Ok(held)
        })
    }

    fn commit<'a>(
        &'a self,
        name: &'a str,
        batch: &'a Batch,
    ) -> StoreFuture<'a, Result<u64, Failure>> {
        Box::pin(async move {
            if self.peer_create.swap(false, Ordering::SeqCst) {
                assert_eq!(batch.change().base, 0);
                let head = self.store.load(name).await?;
                let peer = Blob::new(b"B".to_vec().into());
                let put = nanocode_workspace_fs::Op::Put {
                    path: "file".into(),
                    digest: *peer.digest(),
                    size: 1,
                    mode: 0o644,
                    mtime_ns: 1,
                };
                let change = head.apply(0, &[put], &CAPS)?;
                let winner =
                    Batch::new(change, |_| Some(peer.clone())).map_err(Failure::Missing)?;
                assert_eq!(self.store.commit(name, &winner).await?, 1);
            }
            let version = self.store.commit(name, batch).await?;
            if version == 1
                && let Some(path) = self.block_claim.get()
            {
                std::fs::create_dir(path).map_err(|e| Failure::Backend(e.to_string()))?;
            }
            if self.lose_ack.swap(false, Ordering::SeqCst) {
                return Err(Failure::Backend("lost acknowledgement".into()));
            }
            if version == 1
                && let Some(gates) = self.lose_result.get()
            {
                gates.fault_next(Fault::After);
            }
            Ok(version)
        })
    }
}

struct Host {
    data: Arc<Interleave>,
    dir: PathBuf,
    gates: Option<Arc<dyn GateStore>>,
}

impl Drop for Host {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

impl Host {
    fn new(name: &str) -> Result<Self, Error> {
        Self::configured(name, None, 128 << 20)
    }

    fn configured(name: &str, gates: Option<Arc<MemoryGates>>, budget: u64) -> Result<Self, Error> {
        let host = Self::private(name, gates.map(|store| store as Arc<dyn GateStore>))?;
        host.worker()
            .provision_with_budget(budget)
            .map_err(unavailable)?;
        Ok(host)
    }

    fn private(name: &str, gates: Option<Arc<dyn GateStore>>) -> Result<Self, Error> {
        let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"))
            .join(format!("{}-{name}", std::process::id()));
        let mut builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        std::os::unix::fs::DirBuilderExt::mode(&mut builder, 0o700);
        builder.create(&dir).map_err(unavailable)?;
        Ok(Self {
            data: Arc::default(),
            dir,
            gates,
        })
    }

    fn worker(&self) -> Workspace {
        let worker = Workspace::new(self.data.clone(), binding(), CAPS, GRANTS, self.dir.clone());
        match &self.gates {
            Some(store) => worker.with_gates(store.clone()),
            None => worker,
        }
    }

    fn os(&self) -> Result<Os, Error> {
        Os::create_lite(os::Create {
            programs: vec![os::fs()],
            mount: Some(Mount {
                binding: binding(),
                grants: GRANTS,
                worker: Arc::new(self.worker()),
            }),
            ..os::Create::default()
        })
        .map_err(unavailable)
    }

    fn check(&self, bytes: &[u8], revision: u64) -> Result<(), Error> {
        let head = block_on(self.data.store.load("live")).map_err(unavailable)?;
        assert_eq!(head.version(), revision);
        let digest = head
            .get("file")
            .and_then(nanocode_workspace_fs::Entry::digest)
            .ok_or(Error::NotFound)?;
        let file = block_on(self.data.store.blob(&digest)).map_err(unavailable)?;
        assert_eq!(&**file.bytes(), bytes);
        Ok(())
    }
}

fn unavailable<E: std::fmt::Debug>(cause: E) -> Error {
    use std::io::Write;
    let _ = writeln!(std::io::stderr(), "{cause:?}");
    Error::Unavailable
}

fn append(id: &str, bytes: &[u8]) -> Request {
    Request {
        id: id.into(),
        path: "/w/file".into(),
        op: Op::Append,
        bytes: bytes.into(),
        expected_revision: None,
    }
}

fn read(id: &str) -> Request {
    Request {
        op: Op::Read,
        ..append(id, b"")
    }
}

fn reply(bytes: &[u8], revision: u32) -> Reply {
    Reply {
        bytes: bytes.into(),
        revision,
    }
}

#[test]
fn namespace_receipts_survive_reopen() -> Result<(), Error> {
    for host in [
        Host::new("namespace")?,
        Host::configured("namespace-gated", Some(Arc::default()), 128 << 20)?,
    ] {
        let os = host.os()?;
        let session = os.mount()?;
        for name in ["file", "dir/é", "dir/b", "dir/.hidden", "dir/sub/item"] {
            session.execute(&Request {
                path: format!("/w/{name}"),
                ..append(name, b"A")
            })?;
        }
        let root = Request {
            path: "/w".into(),
            op: Op::List,
            ..read("root")
        };
        let nested = Request {
            id: "nested".into(),
            path: "/w/dir".into(),
            ..root.clone()
        };
        assert_eq!(
            session.execute(&nested)?,
            reply("b\nsub\né\n".as_bytes(), 5)
        );
        let remove = Request {
            op: Op::Remove,
            expected_revision: Some(5),
            ..read("remove")
        };
        let stale = Request {
            id: "stale".into(),
            expected_revision: Some(4),
            ..remove.clone()
        };
        assert_eq!(session.execute(&stale), Err(Error::Conflict));
        assert_eq!(session.execute(&root)?, reply(b"dir\nfile\n", 5));
        assert_eq!(session.execute(&remove)?, reply(b"", 6));
        assert_eq!(session.execute(&read("gone")), Err(Error::NotFound));
        session.execute(&append("again", b"B"))?;
        let reopened = host.os()?;
        let next = reopened.mount()?;
        assert_eq!(next.execute(&remove)?, reply(b"", 6));
        assert_eq!(next.execute(&root)?, reply(b"dir\nfile\n", 5));
        assert_eq!(next.execute(&read("remove")), Err(Error::Conflict));
        host.check(b"B", 7)?;
        let worker = host.worker();
        let narrow = Grants {
            write: false,
            remove: false,
            max_bytes: 8,
            ..GRANTS
        };
        let epoch = worker.claim(&binding(), narrow)?;
        assert_eq!(worker.execute(epoch, &remove), Err(Error::Denied));
        assert_eq!(worker.execute(epoch, &root), Err(Error::Limit));
        let fresh = Request {
            id: "small".into(),
            ..root
        };
        assert_eq!(worker.execute(epoch, &fresh), Err(Error::Limit));
    }
    Ok(())
}

#[test]
fn legacy_claim_denies_namespace_operations() -> Result<(), Error> {
    let host = Host::new("legacy")?;
    let worker = host.worker();
    let epoch = worker.claim(&binding(), GRANTS)?;
    worker.execute(epoch, &append("seed", b"A"))?;
    let path = host.dir.join("claim");
    let mut claim: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&path).map_err(unavailable)?).map_err(unavailable)?;
    let fields = claim.as_object_mut().ok_or(Error::Invalid)?;
    fields.remove("list");
    fields.remove("remove");
    std::fs::write(path, claim.to_string()).map_err(unavailable)?;
    let root = Request {
        op: Op::List,
        path: "/w".into(),
        ..read("root")
    };
    let remove = Request {
        op: Op::Remove,
        expected_revision: Some(1),
        ..read("remove")
    };
    assert_eq!(worker.execute(epoch, &root), Err(Error::Denied));
    assert_eq!(worker.execute(epoch, &remove), Err(Error::Denied));
    assert_eq!(worker.execute(epoch, &read("ok"))?, reply(b"A", 1));
    Ok(())
}

#[test]
fn runtime_cache_follows_the_publication_epoch() -> Result<(), Error> {
    let host = Host::new("handoff")?;
    let os = host.os()?;
    let session = os.mount()?;
    session.execute(&append("one", b"B"))?;
    let lock = std::fs::File::open(&host.dir).map_err(unavailable)?;
    let starts = std::cell::Cell::new(0);
    let mut runtime = host.worker().handoff(|| {
        starts.set(starts.get() + 1);
        block_on(host.data.store.load("live")).map_err(unavailable)
    });
    let inspect = |manifest: &Manifest| {
        assert!(matches!(
            lock.try_lock(),
            Err(std::fs::TryLockError::WouldBlock)
        ));
        Ok(manifest.version())
    };
    assert_eq!(runtime.run(inspect)??, 1);
    assert_eq!(runtime.run(inspect)??, 1);
    assert_eq!(starts.get(), 1);
    assert_eq!(session.execute(&read("old")), Err(Error::Fenced));
    let peer = os.mount()?;
    peer.execute(&append("two", b"X"))?;
    assert_eq!(runtime.run(inspect)??, 2);
    assert_eq!(starts.get(), 2);
    assert_eq!(peer.execute(&read("old")), Err(Error::Fenced));
    assert_eq!(
        runtime.run(|_| Err::<(), _>(Error::Unavailable))?,
        Err(Error::Unavailable)
    );
    assert_eq!(runtime.run(inspect)??, 2);
    assert_eq!(starts.get(), 3);
    // A valid prefix that fills the read buffer cannot hide a malformed tail.
    let path = host.dir.join("claim");
    let mut claim = std::fs::read(&path).map_err(unavailable)?;
    claim.resize(64 << 10, b' ');
    std::fs::write(&path, &claim).map_err(unavailable)?;
    assert_eq!(runtime.run(inspect)??, 2);
    claim.push(b'!');
    std::fs::write(&path, &claim).map_err(unavailable)?;
    assert_eq!(runtime.run(inspect), Err(Error::Unavailable));
    host.check(b"BX", 2)
}

fn gate_session(host: &Host) -> Result<Session, Error> {
    let claim: serde_json::Value =
        serde_json::from_reader(std::fs::File::open(host.dir.join("claim")).map_err(unavailable)?)
            .map_err(unavailable)?;
    let id = claim
        .pointer("/gates/session")
        .and_then(serde_json::Value::as_str)
        .ok_or(Error::Binding)?;
    Ok(Session::new(id))
}

#[test]
fn unchanged_claim_cannot_hide_gate_takeover() -> Result<(), Error> {
    let gates = Arc::new(MemoryGates::new());
    let host = Host::configured("gate-runtime", Some(gates.clone()), 128 << 20)?;
    let mut runtime = host.worker().handoff(|| Ok::<_, Error>(()));
    runtime.run(|()| Ok(()))??;
    block_on(gates.claim(&gate_session(&host)?)).map_err(unavailable)?;
    assert_eq!(gates.meter().appends, 0);
    assert_eq!(runtime.run(|()| Ok(())), Err(Error::Fenced));
    Ok(())
}

#[cfg(feature = "sqlite")]
#[test]
fn sqlite_handoff_observes_external_gate_with_unchanged_claim() -> Result<(), Error> {
    use nanocode_gatelog::SqlGates;
    use nanocode_store_sqlite::{GATES, Sqlite, Synchronous};
    use zembed_nanocode::sqlite::Home;

    let db = Host::private("sqlite-home", None)?;
    let mut home = Home::open(&db.dir).map_err(unavailable)?;
    let connection =
        Arc::new(Sqlite::open(&db.dir.join(GATES), Synchronous::Full).map_err(unavailable)?);
    let gates = Arc::new(block_on(SqlGates::sole(connection.clone())).map_err(unavailable)?);
    let missing = Session::new("unclaimed");
    assert_eq!(block_on(gates.tip(&missing)).map_err(unavailable)?, None);
    assert_eq!(
        block_on(home.store().tip(&missing)).map_err(unavailable)?,
        None
    );
    {
        let host = Host::private("sqlite-journal", Some(home.store()))?;
        assert!(home.close().is_err());
        host.worker().provision().map_err(unavailable)?;
        let session = gate_session(&host)?;
        let check_tip = |last| {
            let expected = block_on(gates.tip(&session))
                .map_err(unavailable)?
                .ok_or(Error::Binding)?;
            assert_eq!(expected.head.last, last);
            assert_eq!(expected.check.is_some(), last != 0);
            assert_eq!(
                block_on(home.store().tip(&session)).map_err(unavailable)?,
                Some(expected)
            );
            Ok::<_, Error>(())
        };
        check_tip(0)?;
        let os = host.os()?;
        let mount = os.mount()?;
        assert_eq!(mount.execute(&append("one", b"A"))?, reply(b"A", 1));
        check_tip(2)?;
        assert_eq!(mount.execute(&append("two", b"B"))?, reply(b"AB", 2));
        check_tip(4)?;

        let mut runtime = host.worker().handoff(|| Ok::<_, Error>(()));
        runtime.run(|()| Ok(()))??;
        // Deliberately bypass the shared journal lock without changing the gate epoch.
        let claim = host.dir.join("claim");
        let saved = std::fs::read(&claim).map_err(unavailable)?;
        let peer = db.dir.join("peer");
        std::fs::create_dir(&peer).map_err(unavailable)?;
        std::fs::write(peer.join("claim"), &saved).map_err(unavailable)?;
        let writer = Workspace::new(host.data.clone(), binding(), CAPS, GRANTS, peer)
            .with_gates(gates.clone());
        let epoch = writer.claim(&binding(), GRANTS)?;
        assert_eq!(writer.execute(epoch, &read("peer"))?, reply(b"AB", 2));
        assert_eq!(std::fs::read(claim).map_err(unavailable)?, saved);
        assert_eq!(runtime.run(|()| Ok(())), Err(Error::Uncertain));
        check_tip(6)?;
    }
    drop(gates);
    block_on(connection.close()).map_err(unavailable)?;
    home.close().map_err(unavailable)
}

#[test]
fn takeover_during_blob_wait_fences_publication() -> Result<(), Error> {
    let gates = Arc::new(MemoryGates::new());
    let host = Host::configured("gate-takeover", Some(gates.clone()), 128 << 20)?;
    let os = host.os()?;
    let session = os.mount()?;
    session.execute(&append("seed", b"A"))?;
    *host.data.takeover.lock().map_err(|_| Error::Unavailable)? =
        Some((gates, gate_session(&host)?));
    let result = session.execute(&append("late", b"C"));
    host.check(b"A", 1)?;
    assert_eq!(result, Err(Error::Fenced));
    Ok(())
}

#[test]
fn delayed_read_and_stale_edit() -> Result<(), Error> {
    let host = Host::new("read")?;
    let os = host.os()?;
    let session = os.mount()?;
    session.execute(&append("seed", b"A"))?;
    host.data.after_blob.store(true, Ordering::SeqCst);
    let observed = session.execute(&read("snapshot"))?;
    assert_eq!(observed, reply(b"A", 1));
    let edit = Request {
        op: Op::Replace,
        expected_revision: Some(observed.revision),
        ..append("edit", b"X")
    };
    assert_eq!(session.execute(&edit), Err(Error::Conflict));
    host.check(b"AB", 2)?;
    let current = Request {
        id: "fresh".into(),
        expected_revision: Some(2),
        ..edit
    };
    assert_eq!(session.execute(&current)?, reply(b"X", 3));
    assert_eq!(session.execute(&current)?, reply(b"X", 3));
    host.check(b"X", 3)
}

#[test]
fn create_conflict_survives_takeover_without_another_lookup() -> Result<(), Error> {
    for gates in [None, Some(Arc::default())] {
        let host = Host::configured("race", gates, 128 << 20)?;
        let create = Request {
            op: Op::Create,
            ..append("create", b"A")
        };
        let lookup = read("lookup");
        assert_eq!(host.os()?.mount()?.execute(&lookup), Err(Error::NotFound));
        host.data.peer_create.store(true, Ordering::SeqCst);
        assert_eq!(host.os()?.mount()?.execute(&create), Err(Error::Conflict));
        host.check(b"B", 1)?;
        host.data.offline.store(true, Ordering::SeqCst);
        assert_eq!(host.os()?.mount()?.execute(&lookup), Err(Error::NotFound));
        assert_eq!(host.os()?.mount()?.execute(&create), Err(Error::Conflict));
        host.data.offline.store(false, Ordering::SeqCst);
        assert_eq!(host.os()?.mount()?.execute(&read("now"))?, reply(b"B", 1));
        let other = Request {
            id: "other".into(),
            ..create
        };
        assert_eq!(host.os()?.mount()?.execute(&other), Err(Error::Conflict));
        host.check(b"B", 1)?;
    }
    Ok(())
}

#[test]
fn create_receipt_precedes_presence_after_restart() -> Result<(), Error> {
    for gates in [None, Some(Arc::default())] {
        let host = Host::configured("created", gates, 128 << 20)?;
        let create = Request {
            op: Op::Create,
            ..append("empty", b"")
        };
        let os = host.os()?;
        let session = os.mount()?;
        assert_eq!(session.execute(&create)?, reply(b"", 1));
        let other = Request {
            op: Op::Create,
            ..append("other", b"A")
        };
        assert_eq!(session.execute(&other), Err(Error::Conflict));
        assert_eq!(session.execute(&append("peer", b"B"))?, reply(b"B", 2));
        let restored = host.os()?;
        let next = restored.mount()?;
        assert_eq!(session.execute(&create), Err(Error::Fenced));
        assert_eq!(next.execute(&create)?, reply(b"", 1));
        assert_eq!(next.execute(&append("empty", b"")), Err(Error::Conflict));
        host.check(b"B", 2)?;
    }
    Ok(())
}

#[test]
fn delayed_append_rebuilds_suffix() -> Result<(), Error> {
    let host = Host::new("append")?;
    let os = host.os()?;
    let session = os.mount()?;
    session.execute(&append("seed", b"A"))?;
    host.data.after_blob.store(true, Ordering::SeqCst);
    assert_eq!(session.execute(&append("late", b"C"))?, reply(b"ABC", 3));
    host.check(b"ABC", 3)
}

#[test]
fn receipts_survive_new_worker_and_fence() -> Result<(), Error> {
    let host = Host::new("replay")?;
    let os = host.os()?;
    let old = os.mount()?;
    old.execute(&append("seed", b"A"))?;
    let effect = append("saved", b"B");
    assert_eq!(old.execute(&effect)?, reply(b"AB", 2));
    old.execute(&read("snapshot"))?;
    let other = Binding {
        workspace: "other".into(),
        ..binding()
    };
    assert_eq!(host.worker().claim(&other, GRANTS), Err(Error::Binding));
    let substitute = Workspace::new(
        host.data.clone(),
        other.clone(),
        CAPS,
        GRANTS,
        host.dir.clone(),
    );
    assert_eq!(substitute.claim(&other, GRANTS), Err(Error::Binding));
    assert_eq!(old.execute(&append("advance", b"C"))?, reply(b"ABC", 3));
    let restored = host.os()?;
    let new = restored.mount()?;
    assert_eq!(old.execute(&effect), Err(Error::Fenced));
    assert_eq!(old.execute(&append("old", b"X")), Err(Error::Fenced));
    assert_eq!(new.execute(&effect)?, reply(b"AB", 2));
    assert_eq!(new.execute(&read("snapshot"))?, reply(b"AB", 2));
    assert_eq!(new.execute(&append("saved", b"X")), Err(Error::Conflict));
    assert_eq!(new.execute(&read("current"))?, reply(b"ABC", 3));
    host.check(b"ABC", 3)
}

#[test]
fn bulk_replays_prefix_without_dispatch() -> Result<(), Error> {
    let host = Host::new("prefix")?;
    let batch = [append("a", b"A"), append("b", b"B"), append("c", b"CDE")];
    let os = host.os()?;
    let view = os
        .scope(os::Scope {
            mount: Some(Grants {
                max_bytes: 2,
                ..GRANTS
            }),
            ..os::Scope::default()
        })
        .map_err(unavailable)?;
    assert_eq!(view.mount()?.bulk(&batch), Err(Error::Limit));
    host.check(b"AB", 2)?;
    let results = host.os()?.mount()?.bulk(&batch)?;
    assert_eq!(
        results,
        [reply(b"A", 1), reply(b"AB", 2), reply(b"ABCDE", 3)]
    );
    host.check(b"ABCDE", 3)
}

#[test]
fn ambiguous_commit_blocks_bulk_suffix() -> Result<(), Error> {
    for op in [Op::Append, Op::Create] {
        check_lost(&Host::new("lost")?, op)?;
        let gated = Host::configured("lost-gated", Some(Arc::default()), 128 << 20)?;
        check_lost(&gated, op)?;
    }
    Ok(())
}

fn check_lost(host: &Host, op: Op) -> Result<(), Error> {
    host.data.lose_ack.store(true, Ordering::SeqCst);
    let first = Request {
        op,
        ..append("lost", b"A")
    };
    let batch = [first, append("next", b"B")];
    assert_eq!(host.os()?.mount()?.bulk(&batch), Err(Error::Uncertain));
    assert_eq!(host.os()?.mount()?.bulk(&batch), Err(Error::Uncertain));
    assert_eq!(
        host.os()?.mount()?.execute(&append("new", b"X")),
        Err(Error::Uncertain)
    );
    host.check(b"A", 1)
}

#[test]
fn larger_claim_retries_precommit_limit() -> Result<(), Error> {
    let host = Host::new("limit")?;
    retry_limit(&host)?;
    let gated = Host::configured("gate-limit", Some(Arc::default()), 128 << 20)?;
    retry_limit(&gated)
}

fn retry_limit(host: &Host) -> Result<(), Error> {
    let os = host.os()?;
    os.mount()?.execute(&append("seed", b"AB"))?;
    let view = os
        .scope(os::Scope {
            mount: Some(Grants {
                max_bytes: 2,
                ..GRANTS
            }),
            ..os::Scope::default()
        })
        .map_err(unavailable)?;
    let effect = append("third", b"C");
    assert_eq!(view.mount()?.execute(&effect), Err(Error::Limit));
    host.check(b"AB", 1)?;
    assert_eq!(host.os()?.mount()?.execute(&effect)?, reply(b"ABC", 2));
    host.check(b"ABC", 2)
}

#[test]
fn reserve_receipt_before_dispatch() -> Result<(), Error> {
    // One local pair fits, but another pair would exceed the budget at the grant ceiling.
    let host = Host::configured("budget", None, 19000)?;
    let effect = append("one", b"A");
    host.os()?.mount()?.execute(&effect)?;
    assert_eq!(
        host.os()?.mount()?.execute(&append("two", b"B")),
        Err(Error::Limit)
    );
    assert_eq!(host.os()?.mount()?.execute(&effect)?, reply(b"A", 1));
    host.check(b"A", 1)?;
    let gates = Arc::new(MemoryGates::new());
    let limited = Host::configured("gate-budget", Some(gates.clone()), 1024)?;
    assert_eq!(limited.os()?.mount()?.execute(&effect), Err(Error::Limit));
    assert_eq!(gates.meter().appends, 0);
    assert_eq!(
        block_on(limited.data.store.load("live"))
            .map_err(unavailable)?
            .version(),
        0
    );
    Ok(())
}

#[test]
fn gate_facts_replay_without_local_receipts() -> Result<(), Error> {
    let gates = Arc::new(MemoryGates::new());
    let host = Host::configured("facts", Some(gates.clone()), 128 << 20)?;
    let os = host.os()?;
    let first = os.mount()?;
    let saved = append("saved", b"AB");
    first.execute(&saved)?;
    first.execute(&append("advance", b"C"))?;
    assert_eq!(gates.meter().appends, 4);
    assert_eq!(
        std::fs::read_dir(&host.dir).map_err(unavailable)?.count(),
        1
    );
    let wrong = host.worker().with_gates(Arc::new(MemoryGates::new()));
    assert_eq!(wrong.claim(&binding(), GRANTS), Err(Error::Binding));
    assert_eq!(first.execute(&saved)?, reply(b"AB", 1));
    let restored = host.os()?;
    let second = restored.mount()?;
    assert_eq!(first.execute(&saved), Err(Error::Fenced));
    assert_eq!(second.execute(&saved)?, reply(b"AB", 1));
    assert_eq!(second.execute(&append("saved", b"X")), Err(Error::Conflict));
    assert_eq!(gates.meter().appends, 4);
    assert_eq!(second.execute(&read("current"))?, reply(b"ABC", 2));
    assert_eq!(gates.meter().appends, 6);
    host.check(b"ABC", 2)
}

#[test]
fn confirmed_local_result_releases_pending_guard() -> Result<(), Error> {
    let host = Host::new("local-result-ack")?;
    let pending = host.dir.join("pending");
    assert!(host.data.block_claim.set(pending.clone()).is_ok());
    let effect = append("saved", b"AB");
    assert_eq!(host.os()?.mount()?.execute(&effect), Err(Error::Uncertain));
    std::fs::remove_dir(pending).map_err(unavailable)?;
    let mut runtime = host
        .worker()
        .handoff(|| block_on(host.data.store.load("live")));
    let inspect = |manifest: &Manifest| Ok(manifest.version());
    assert!(matches!(runtime.run(inspect), Err(Error::Uncertain)));
    assert_eq!(host.os()?.mount()?.execute(&effect)?, reply(b"AB", 1));
    assert_eq!(runtime.run(inspect)?.map_err(unavailable)?, 1);
    host.os()?.mount()?.execute(&append("next", b"C"))?;
    host.check(b"ABC", 2)
}

#[test]
fn confirmed_gate_result_releases_pending_guard() -> Result<(), Error> {
    let gates = Arc::new(MemoryGates::new());
    let host = Host::configured("result-ack", Some(gates.clone()), 128 << 20)?;
    assert!(host.data.lose_result.set(gates.clone()).is_ok());
    let effect = append("saved", b"AB");
    assert_eq!(host.os()?.mount()?.execute(&effect), Err(Error::Uncertain));
    assert_eq!(gates.meter().appends, 2);
    assert_eq!(host.os()?.mount()?.execute(&effect)?, reply(b"AB", 1));
    assert_eq!(gates.meter().appends, 2);
    host.os()?.mount()?.execute(&append("next", b"C"))?;
    host.check(b"ABC", 2)
}

#[test]
fn lost_gate_ack_blocks_dispatch_across_claims() -> Result<(), Error> {
    let gates = Arc::new(MemoryGates::new());
    let host = Host::configured("gate-lost", Some(gates.clone()), 128 << 20)?;
    gates.fault_next(Fault::After);
    let effect = append("uncertain", b"A");
    assert_eq!(host.os()?.mount()?.execute(&effect), Err(Error::Uncertain));
    assert_eq!(host.os()?.mount()?.execute(&effect), Err(Error::Uncertain));
    assert_eq!(
        host.os()?.mount()?.execute(&append("new", b"X")),
        Err(Error::Uncertain)
    );
    assert_eq!(gates.meter().appends, 1);
    assert_eq!(
        block_on(host.data.store.load("live"))
            .map_err(unavailable)?
            .version(),
        0
    );
    Ok(())
}
