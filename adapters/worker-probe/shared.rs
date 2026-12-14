//! Compare the Nanocode runtime worker and zembed on one store.
//! Nanocode 3bd6e6f9, bin/nanocode-sim/src/workspacestack.rs and runtime/workspace/src/worker.rs.

use nanocode_shell::{HostInfo, Identity, Limits, NoCommands};
use nanocode_sync::block_on;
use nanocode_workspace::{Command, Config, Ended, Platform, Workspace};
use nanocode_workspace_fs::{Caps, Entry, MemStore, Store, WorkspaceFs};
use std::{fs, os::unix::fs::DirBuilderExt, path::PathBuf, rc::Rc, sync::Arc};
use zembed::{
    Os, os,
    os::mount::{Binding, Error, Grants, Mount, Op, Reply, Request, Worker},
};
use zembed_nanocode::Workspace as Adapter;

const NAME: &str = "live";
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

fn peer(store: Arc<dyn Store>) -> Workspace {
    Workspace::start(Config {
        files: Arc::new(move || {
            Rc::new(
                block_on(WorkspaceFs::open(
                    store.clone(),
                    NAME,
                    CAPS,
                    Rc::new(Platform),
                ))
                .expect("open shared manifest on worker"),
            )
        }),
        machine: Arc::new(|| Rc::new(Platform)),
        commands: Arc::new(|| Rc::new(NoCommands)),
        fetch: None,
        credentials: None,
        identity: Identity {
            info: HostInfo::default(),
            pid: 1,
            user: b"probe".to_vec(),
            group: b"probe".to_vec(),
            home: b"/".to_vec(),
        },
        limits: Limits {
            fuel: 1 << 20,
            output: 1024,
            file: CAPS.file_bytes,
            operations: 256,
            depth: 32,
            memory: 1 << 22,
        },
        env: vec![],
        without: vec![],
        strict: true,
        git: false,
        slice: 4096,
    })
    .expect("start Nanocode worker")
}

struct Receipts(PathBuf);

impl Drop for Receipts {
    fn drop(&mut self) {
        fs::remove_dir_all(&self.0).expect("remove private receipts");
    }
}

fn open(worker: Adapter) -> Os {
    Os::create_lite(os::Create {
        programs: vec![os::fs()],
        mount: Some(Mount {
            binding: worker.binding(),
            grants: GRANTS,
            worker: Arc::new(worker),
        }),
        ..os::Create::default()
    })
    .expect("create mounted OS")
}

fn check(store: &dyn Store, expected: &Reply) {
    let head = block_on(store.load(NAME)).expect("load manifest");
    assert_eq!(head.version(), u64::from(expected.revision));
    let digest = head.get("file").and_then(Entry::digest).expect("file");
    let blob = block_on(store.blob(&digest)).expect("read content by digest");
    assert_eq!(&**blob.bytes(), expected.bytes);
    eprintln!("store: {expected:?}");
}

fn append_b(worker: &Workspace) {
    assert_eq!(
        block_on(worker.read(b"/file")).unwrap(),
        Some(b"A".to_vec())
    );
    // Only Nanocode's in-process printf and virtual redirection, never a host shell.
    let result = block_on(worker.run(Command {
        script: "printf B >> /file".into(),
        cwd: b"/".to_vec(),
        env: vec![],
        stdin: None,
        timeout: None,
    }))
    .expect("run virtual append");
    assert_eq!(result.ran.ended, Ended::Exited(0), "{result:?}");
    assert!(result.ran.stderr.is_empty());
    assert_eq!(
        block_on(worker.read(b"/file")).unwrap(),
        Some(b"AB".to_vec())
    );
    eprintln!("Nanocode: A -> AB");
}

fn read(id: &str) -> Request {
    Request {
        id: id.into(),
        path: "/w/file".into(),
        op: Op::Read,
        bytes: vec![],
        expected_revision: None,
    }
}

fn reply(bytes: &[u8], revision: u32) -> Reply {
    Reply {
        bytes: bytes.into(),
        revision,
    }
}

#[test]
fn shared_worker() -> Result<(), Error> {
    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR")).join(std::process::id().to_string());
    fs::DirBuilder::new().mode(0o700).create(&dir).unwrap();
    let receipts = Receipts(dir);
    let dir = &receipts.0;
    let store: Arc<dyn Store> = Arc::new(MemStore::default());
    let binding = Binding {
        tenant: "tenant".into(),
        provider: "nanocode".into(),
        workspace: NAME.into(),
        incarnation: "first".into(),
    };
    let adapter = || Adapter::new(store.clone(), binding.clone(), CAPS, GRANTS, dir.clone());
    adapter().provision().unwrap();
    let seed = Request {
        op: Op::Append,
        bytes: b"A".to_vec(),
        ..read("seed")
    };
    let a = reply(b"A", 1);
    // Nanocode crates/core/shell/src/file.rs:455 appends empty bytes on open, then :303 writes B.
    let ab = reply(b"AB", 3);
    let x = reply(b"X", 4);
    {
        let os = open(adapter());
        let session = os.mount()?;
        assert_eq!(session.execute(&seed)?, a);
        let snapshot = session.execute(&read("before"))?;
        assert_eq!(snapshot, a);
        check(store.as_ref(), &a);
        let worker = peer(store.clone());
        append_b(&worker);
        check(store.as_ref(), &ab);
        let stale = Request {
            op: Op::Replace,
            bytes: x.bytes.clone(),
            expected_revision: Some(snapshot.revision),
            ..read("stale")
        };
        let result = session.execute(&stale);
        eprintln!("zembed replace at revision 1: {result:?}");
        assert_eq!(result, Err(Error::Conflict));
        check(store.as_ref(), &ab);
        let current = session.execute(&read("after"))?;
        assert_eq!(current, ab);
        let fresh = Request {
            id: "fresh".into(),
            expected_revision: Some(current.revision),
            ..stale
        };
        assert_eq!(session.execute(&fresh)?, x);
        check(store.as_ref(), &x);
        // WorkspaceFs caches the open manifest and its blobs. Reopen for a fresh view.
        let cached = block_on(worker.read(b"/file")).expect("read open worker");
        eprintln!("open Nanocode worker after external replace: {cached:?}");
        assert_eq!(cached, Some(ab.bytes));
    }
    let os = open(adapter());
    let session = os.mount()?;
    assert_eq!(session.execute(&seed)?, a);
    assert_eq!(session.execute(&read("reopen"))?, x);
    let reopened = peer(store.clone());
    assert_eq!(
        block_on(reopened.read(b"/file")).unwrap(),
        Some(x.bytes.clone())
    );
    check(store.as_ref(), &x);
    eprintln!("reopened: seed receipt A@1, both clients read X at store revision 4");
    let root = Request {
        path: "/w".into(),
        op: Op::List,
        ..read("root")
    };
    assert_eq!(session.execute(&root)?, reply(b"file\n", 4));
    let remove = Request {
        op: Op::Remove,
        expected_revision: Some(x.revision),
        ..read("remove")
    };
    assert_eq!(session.execute(&remove)?, reply(b"", 5));
    assert_eq!(block_on(peer(store).read(b"/file")).unwrap(), None);
    let empty = Request {
        id: "empty".into(),
        ..root
    };
    assert_eq!(session.execute(&empty)?, reply(b"", 5));
    Ok(())
}
