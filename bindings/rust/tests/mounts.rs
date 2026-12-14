//! Exercise live claims, interrupted batches and reply validation through the Rust host.
#[path = "../examples/mounts/worker.rs"]
mod worker;

use std::sync::{
    Arc, Mutex,
    atomic::{AtomicBool, Ordering::SeqCst},
};
use zembed::{
    Os, os,
    os::mount::{Binding, Error, Grants, Mount, Op, Reply, Request, Worker},
};

type ResultTest = Result<(), Box<dyn std::error::Error>>;

// Inject faults after the real workspace publishes, never in its journal lookup.
#[derive(Default)]
struct Link {
    workspace: worker::Workspace,
    rebound: AtomicBool,
    claims: Mutex<Vec<Grants>>,
    delivered: Mutex<Vec<String>>,
    fault: Mutex<Option<Fault>>,
}

enum Fault {
    Rebind,
    Oversize,
    Bytes(Vec<u8>),
    MissingOnRemove,
    Disconnect,
    Close(std::sync::Weak<Os>),
    Python(std::sync::Weak<Os>),
}

impl Worker for Link {
    fn binding(&self) -> Binding {
        let mut binding = self.workspace.binding();
        if self.rebound.load(SeqCst) {
            binding.incarnation = "second".into();
        }
        binding
    }

    fn claim(&self, expected: &Binding, grants: Grants) -> Result<u32, Error> {
        self.claims
            .lock()
            .map_err(|_| Error::Unavailable)?
            .push(grants);
        self.workspace.claim(expected, grants)
    }

    fn execute(&self, epoch: u32, request: &Request) -> Result<Reply, Error> {
        self.delivered
            .lock()
            .map_err(|_| Error::Unavailable)?
            .push(request.id.clone());
        let mut reply = self.workspace.execute(epoch, request)?;
        let mut fault = self.fault.lock().map_err(|_| Error::Unavailable)?;
        match fault.take() {
            Some(Fault::Rebind) => self.rebound.store(true, SeqCst),
            Some(Fault::Oversize) => reply.bytes.push(0),
            Some(Fault::Bytes(bytes)) => reply.bytes = bytes,
            Some(Fault::MissingOnRemove) if request.op == Op::Read => {
                *fault = Some(Fault::MissingOnRemove);
            }
            Some(Fault::MissingOnRemove) => return Err(Error::NotFound),
            Some(Fault::Disconnect) => return Err(Error::Unavailable),
            Some(Fault::Close(owner)) => owner.upgrade().ok_or(Error::Closed)?.close(),
            Some(Fault::Python(owner)) => {
                let os = owner.upgrade().ok_or(Error::Closed)?;
                assert_eq!(os.py().exec("print(1)"), Err(os::HostError::Limit));
            }
            None => {}
        }
        Ok(reply)
    }
}

fn options(worker: Arc<dyn Worker>) -> os::Create {
    os::Create {
        programs: vec![os::fs()],
        files: vec![("/work/log".into(), b"private".to_vec())],
        mount: Some(Mount {
            binding: worker.binding(),
            grants: Grants {
                read: true,
                write: true,
                ..Grants::new(4)
            },
            worker,
        }),
        ..Default::default()
    }
}

fn append(id: &str) -> Request {
    Request {
        id: id.into(),
        path: "/w/log".into(),
        op: Op::Append,
        bytes: b"A".to_vec(),
        expected_revision: None,
    }
}

#[test]
fn installation_does_not_claim() -> ResultTest {
    let link = Arc::new(Link::default());
    assert!(matches!(Os::new()?.mount(), Err(Error::Denied)));
    let mut missing = options(link.clone());
    missing.programs.clear();
    missing.files.clear();
    assert!(matches!(
        Os::create_lite(missing),
        Err(os::HostError::Unsupported)
    ));
    for max_bytes in [0, (16 << 20) + 1] {
        let mut invalid = options(link.clone());
        invalid
            .mount
            .as_mut()
            .ok_or(Error::Invalid)?
            .grants
            .max_bytes = max_bytes;
        assert!(matches!(
            Os::create_lite(invalid),
            Err(os::HostError::Limit)
        ));
    }
    let os = Os::create_lite(options(link.clone()))?;
    let bare = os.scope(os::Scope {
        programs: Some(vec![]),
        ..Default::default()
    })?;
    assert!(matches!(bare.mount(), Err(Error::Denied)));
    for write in [false, true] {
        let denied = os.scope(os::Scope {
            mount: Some(Grants {
                write,
                ..Grants::new(1)
            }),
            ..Default::default()
        })?;
        assert!(matches!(denied.mount(), Err(Error::Denied)));
    }
    assert!(
        link.claims
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    Ok(())
}

#[test]
fn authority_only_narrows() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = Os::create_lite(options(link.clone()))?;
    let grants = Grants {
        read: true,
        ..Grants::new(1)
    };
    let reader = os.scope(os::Scope {
        mount: Some(grants),
        ..Default::default()
    })?;
    assert!(matches!(
        reader.scope(os::Scope {
            mount: Some(Grants {
                write: true,
                ..grants
            }),
            ..Default::default()
        }),
        Err(os::HostError::Denied)
    ));
    assert!(matches!(
        reader.scope(os::Scope {
            mount: Some(Grants {
                max_bytes: 2,
                ..grants
            }),
            ..Default::default()
        }),
        Err(os::HostError::Limit)
    ));
    link.rebound.store(true, SeqCst);
    assert!(matches!(reader.mount(), Err(Error::Denied)));
    assert!(
        link.claims
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    link.rebound.store(false, SeqCst);
    let session = reader.mount()?;
    assert_eq!(
        *link.claims.lock().map_err(|_| Error::Unavailable)?,
        [grants]
    );
    assert_eq!(session.execute(&append("a")), Err(Error::Denied));
    assert_eq!(
        session.execute(&Request {
            op: Op::Create,
            ..append("create")
        }),
        Err(Error::Denied)
    );
    assert!(
        link.delivered
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    os.close();
    assert_eq!(session.execute(&append("a")), Err(Error::Closed));
    Ok(())
}

#[test]
fn private_programs_do_not_inherit_the_worker() -> ResultTest {
    use os::jobs::{Action, FileKind, Options, Receipt, Status};
    let link = Arc::new(Link::default());
    let worker = Arc::downgrade(&link);
    let mut config = options(link);
    config.programs.push(os::sh());
    config.programs.push(os::command("probe", |ctx| {
        if ctx.initial {
            return Action::File {
                id: 1,
                kind: FileKind::Read,
                path: "/w/log".into(),
                data: vec![],
            };
        }
        assert_eq!(ctx.reply, Some(os::jobs::Reply::Denied));
        Action::Exit(0)
    }));
    let os = Os::create(config)?;
    assert_eq!(os.mount()?.execute(&append("seed"))?.bytes, b"A");
    let branch = os.fork()?;
    assert_eq!(branch.fs.read_file(b"log", None)?, b"private");
    assert!(matches!(branch.mount(), Err(Error::Denied)));
    assert_eq!(os.sh.exec("cat log")?.stdout, b"private");
    assert_eq!(branch.sh.exec("cat /w/log"), Err(os::HostError::Denied));
    let commands = os.scope(os::Scope::default())?.command;
    let mut job = commands.spawn(Options {
        name: "probe",
        ..Options::default()
    })?;
    assert_eq!(
        job.wait()?,
        &Receipt {
            status: Status::Exited(0),
            stdout: vec![],
            stderr: vec![],
            truncated: false,
            fuel: 2,
        }
    );
    let mut cell = os.js.spawn("text(await tools.mount('/w/log'))")?;
    let snapshot = cell.snapshot()?;
    drop(cell);
    drop(os);
    assert!(worker.upgrade().is_none());
    let peer = Os::new()?;
    let mut restored = peer.js.restore(&snapshot)?;
    assert_eq!(restored.state().status, zembed::Status::Waiting);
    assert!(matches!(peer.mount(), Err(Error::Denied)));
    assert_eq!(
        restored.resolve(1, zembed::json!("manual"))?.events,
        [zembed::Event::Output(zembed::Output::Text("manual".into()))]
    );
    Ok(())
}

#[test]
fn worker_cannot_reenter_the_active_python_bridge() -> ResultTest {
    let link = Arc::new(Link::default());
    let mut config = options(link.clone());
    config.programs.extend([os::sh(), os::python()]);
    let os = Arc::new(Os::create_lite(config)?);
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Python(Arc::downgrade(&os)));
    let source = "python -c \"open('/w/log','a').write('A')\"; cat /w/log";
    assert_eq!(os.sh.exec(source)?.stdout, b"A");
    assert_eq!(os.py().exec("print(2)")?.stdout, "2\n");
    Ok(())
}

#[test]
fn shell_claims_once_and_resumes_across_effects() -> ResultTest {
    let link = Arc::new(Link::default());
    let mut config = options(link.clone());
    config.programs.push(os::sh());
    let grants = config.mount.as_ref().ok_or(Error::Invalid)?.grants;
    let os = Os::create_lite(config)?;
    let source = "printf A >> /w/a; cat /w/a; printf B > /w/a; cat /w/a";
    assert!(os.sh.inspect(source)?.supported);
    assert_eq!(os.sh.exec("cat log")?.stdout, b"private");
    let read_only = Grants {
        read: true,
        ..Grants::new(2)
    };
    let reader = os.scope(os::Scope {
        mount: Some(read_only),
        ..Default::default()
    })?;
    assert_eq!(
        reader.sh.exec("printf X >> /w/a"),
        Err(os::HostError::Denied)
    );
    let bare = os.scope(os::Scope {
        programs: Some(vec!["sh".into(), "cat".into()]),
        ..Default::default()
    })?;
    assert_eq!(bare.sh.exec("cat /w/a"), Err(os::HostError::Denied));
    assert!(
        link.claims
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    assert_eq!(
        os.sh.exec(source)?,
        os::shell::Output {
            stdout: b"AB".to_vec(),
            stderr: vec![],
            exit_code: 0,
        }
    );
    assert_eq!(reader.sh.exec("cat /w/a")?.stdout, b"B");
    assert_eq!(
        *link.claims.lock().map_err(|_| Error::Unavailable)?,
        [grants, read_only]
    );
    assert_eq!(
        link.workspace
            .0
            .lock()
            .map_err(|_| Error::Unavailable)?
            .journal
            .len(),
        6
    );
    Ok(())
}

fn namespace(worker: Arc<dyn Worker>, max_bytes: u32) -> Result<Os, os::HostError> {
    let mut config = options(worker);
    config.programs.push(os::sh());
    let grants = &mut config.mount.as_mut().ok_or(os::HostError::Denied)?.grants;
    grants.list = true;
    grants.remove = true;
    grants.max_bytes = max_bytes;
    Os::create_lite(config)
}

#[test]
fn shell_checks_list_and_remove_before_claim() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = namespace(link.clone(), 5)?;
    let plain = Grants {
        read: true,
        write: true,
        ..Grants::new(5)
    };
    let child = os.scope(os::Scope {
        mount: Some(plain),
        ..Default::default()
    })?;
    for (command, wider) in [
        (
            "ls /w",
            Grants {
                list: true,
                ..plain
            },
        ),
        (
            "rm -f /w/a",
            Grants {
                remove: true,
                ..plain
            },
        ),
    ] {
        assert_eq!(child.sh.exec(command), Err(os::HostError::Denied));
        assert!(matches!(
            child.scope(os::Scope {
                mount: Some(wider),
                ..Default::default()
            }),
            Err(os::HostError::Denied)
        ));
    }
    assert!(
        link.claims
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    let session = child.mount()?;
    for (op, expected_revision) in [(Op::List, None), (Op::Remove, Some(1))] {
        let request = Request {
            op,
            expected_revision,
            bytes: vec![],
            ..append("denied")
        };
        assert_eq!(session.execute(&request), Err(Error::Denied));
    }
    Ok(())
}

#[test]
fn shell_lists_visible_children_and_removes_at_the_read_revision() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = namespace(link.clone(), 5)?;
    let seed = os.mount()?;
    let paths = [
        "/w/d/é",
        "/w/d/a",
        "/w/d/.secret",
        "/w/.hidden",
        "/w/z",
        "/w/z",
    ];
    for (index, path) in paths.into_iter().enumerate() {
        seed.execute(&Request {
            path: path.into(),
            ..append(&index.to_string())
        })?;
    }
    let grants = Grants {
        read: true,
        list: true,
        ..Grants::new(5)
    };
    let reader = os.scope(os::Scope {
        mount: Some(grants),
        ..Default::default()
    })?;
    assert_eq!(
        reader.sh.exec("ls /w; ls /w/d")?.stdout,
        "d\nz\na\né\n".as_bytes()
    );
    assert_eq!(reader.sh.exec("rm -f /w/z"), Err(os::HostError::Denied));
    let small = reader.scope(os::Scope {
        mount: Some(Grants {
            max_bytes: 4,
            ..grants
        }),
        ..Default::default()
    })?;
    assert_eq!(
        small.sh.exec("ls /w/d"),
        Err(os::HostError::Mount(Error::Limit))
    );
    assert_eq!(
        os.sh.exec("rm -f /w/z; rm -f /w/z; ls /w")?,
        os::shell::Output {
            stdout: b"d\n".to_vec(),
            stderr: vec![],
            exit_code: 0
        }
    );
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::MissingOnRemove);
    assert_eq!(
        os.sh.exec("rm -f /w/d/a"),
        Err(os::HostError::Mount(Error::NotFound))
    );
    Ok(())
}

#[test]
fn session_checks_listing_and_removal_receipts() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = namespace(link.clone(), 65_537)?;
    let session = os.mount()?;
    let list = Request {
        op: Op::List,
        path: "/w".into(),
        bytes: vec![],
        ..append("list")
    };
    for bytes in ["z\na\n", "a\na\n", "a/b\n", ".hidden\n", "a"] {
        *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Bytes(bytes.into()));
        assert_eq!(session.execute(&list), Err(Error::Invalid));
    }
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Bytes(vec![0; 65_537]));
    assert_eq!(session.execute(&list), Err(Error::Limit));
    let original = session.execute(&append("first"))?;
    let remove = Request {
        op: Op::Remove,
        expected_revision: Some(original.revision),
        bytes: vec![],
        ..append("remove")
    };
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Oversize);
    assert_eq!(session.execute(&remove), Err(Error::Invalid));
    session.execute(&append("recreate"))?;
    assert_eq!(
        session.execute(&remove)?,
        Reply {
            bytes: vec![],
            revision: 2
        }
    );
    assert_eq!(
        session.execute(&Request {
            id: "stale".into(),
            ..remove
        }),
        Err(Error::Conflict)
    );
    Ok(())
}

#[test]
fn shell_drops_failed_effects_without_retry_or_fallback() -> ResultTest {
    let link = Arc::new(Link::default());
    let mut config = options(link.clone());
    config.programs.push(os::sh());
    let os = Arc::new(Os::create_lite(config)?);
    // A leaked continuation exhausts all eight native slots before the next script.
    // Link does not opt in to atomic creation. Only the lookup may reach it.
    for _ in 0..8 {
        assert_eq!(
            os.sh.exec("printf X > /w/log"),
            Err(os::HostError::Mount(Error::Unsupported))
        );
    }
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Disconnect);
    assert_eq!(
        os.sh.exec("printf A >> /w/log; printf B >> /w/log"),
        Err(os::HostError::Mount(Error::Unavailable))
    );
    assert_eq!(
        link.delivered.lock().map_err(|_| Error::Unavailable)?.len(),
        9
    );
    assert_eq!(os.sh.exec("cat /w/log; cat log")?.stdout, b"Aprivate");
    // The worker must be able to close the owner before returning a receipt.
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Close(Arc::downgrade(&os)));
    assert_eq!(
        os.sh.exec("cat /w/log"),
        Err(os::HostError::Mount(Error::Closed))
    );
    assert_eq!(os.sh.exec("cat log"), Err(os::HostError::Closed));
    Ok(())
}

#[test]
fn descendants_cannot_recover_mount_rights() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = Os::create(options(link.clone()))?;
    for scope in [
        os::Scope {
            programs: Some(vec!["js".into()]),
            ..Default::default()
        },
        os::Scope {
            mount: Some(Grants::new(4)),
            ..Default::default()
        },
    ] {
        let mut child = os.scope(scope)?.scope(os::Scope::default())?;
        // Moving an interpreter from a sibling must not move its mount with it.
        child.js = os.scope(os::Scope::default())?.js;
        assert!(matches!(child.mount(), Err(Error::Denied)));
        assert!(matches!(
            child.scope(os::Scope {
                mount: Some(Grants {
                    read: true,
                    ..Grants::new(4)
                }),
                ..Default::default()
            }),
            Err(os::HostError::Denied)
        ));
    }
    assert!(
        link.claims
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    Ok(())
}

#[test]
fn guard_before_dispatch() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = Os::create_lite(options(link.clone()))?;
    let session = os.mount()?;
    for (path, error) in [
        ("/work/log", Error::Denied),
        ("log", Error::Denied),
        ("/w/../log", Error::Invalid),
        ("/w//log", Error::Invalid),
        ("/w/a/./log", Error::Invalid),
        ("/w/log\0", Error::Invalid),
    ] {
        assert_eq!(
            session.execute(&Request {
                path: path.into(),
                ..append("a")
            }),
            Err(error)
        );
    }
    for invalid in [
        append(""),
        Request {
            op: Op::Read,
            ..append("a")
        },
        Request {
            op: Op::Replace,
            ..append("a")
        },
        Request {
            op: Op::Create,
            expected_revision: Some(1),
            ..append("a")
        },
        Request {
            expected_revision: Some(1),
            ..append("a")
        },
    ] {
        assert_eq!(session.execute(&invalid), Err(Error::Invalid));
    }
    assert_eq!(
        session.execute(&Request {
            op: Op::Create,
            ..append("create")
        }),
        Err(Error::Unsupported)
    );
    assert_eq!(
        session.execute(&Request {
            bytes: vec![0; 5],
            ..append("a")
        }),
        Err(Error::Limit)
    );
    link.rebound.store(true, SeqCst);
    assert_eq!(session.execute(&append("a")), Err(Error::Denied));
    assert!(
        link.delivered
            .lock()
            .map_err(|_| Error::Unavailable)?
            .is_empty()
    );
    Ok(())
}

#[test]
fn missing_read_survives_a_peer_create() -> ResultTest {
    let os = Os::create_lite(options(Arc::new(worker::Workspace::default())))?;
    let lookup = Request {
        op: Op::Read,
        bytes: vec![],
        ..append("lookup")
    };
    assert_eq!(os.mount()?.execute(&lookup), Err(Error::NotFound));
    os.mount()?.execute(&Request {
        op: Op::Create,
        bytes: b"B".to_vec(),
        ..append("peer")
    })?;
    let next = os.mount()?;
    assert_eq!(next.execute(&lookup), Err(Error::NotFound));
    let fresh = Request {
        id: "fresh".into(),
        ..lookup
    };
    assert_eq!(next.execute(&fresh)?.bytes, b"B");
    Ok(())
}

#[test]
fn create_replays_the_original_file_without_overwriting_edits() -> ResultTest {
    let os = namespace(Arc::new(worker::Workspace::default()), 4)?;
    let first = os.mount()?;
    let create = Request {
        op: Op::Create,
        bytes: vec![],
        ..append("create")
    };
    let original = Reply {
        bytes: vec![],
        revision: 1,
    };
    assert_eq!(first.execute(&create)?, original);
    let other = Request {
        id: "other".into(),
        ..create.clone()
    };
    assert_eq!(first.execute(&other), Err(Error::Conflict));
    let next = os.mount()?;
    assert_eq!(next.execute(&other), Err(Error::Conflict));
    assert_eq!(next.execute(&append("other")), Err(Error::Conflict));
    let current = Reply {
        bytes: b"A".to_vec(),
        revision: 2,
    };
    assert_eq!(next.execute(&append("edit"))?, current);
    assert_eq!(next.execute(&create)?, original);
    assert_eq!(
        next.execute(&Request {
            op: Op::Read,
            id: "read".into(),
            ..create.clone()
        })?,
        current
    );
    next.execute(&Request {
        op: Op::Remove,
        id: "remove".into(),
        expected_revision: Some(current.revision),
        ..create.clone()
    })?;
    // Neither a saved conflict nor a saved success can recreate the removed file.
    assert_eq!(next.execute(&other), Err(Error::Conflict));
    assert_eq!(next.execute(&create)?, original);
    let missing = Request {
        op: Op::Read,
        id: "removed".into(),
        ..create.clone()
    };
    assert_eq!(next.execute(&missing), Err(Error::NotFound));
    assert_eq!(
        next.execute(&Request {
            id: "fresh".into(),
            ..create
        })?
        .revision,
        4
    );
    assert_eq!(next.execute(&missing), Err(Error::NotFound));
    assert_eq!(
        next.execute(&Request {
            op: Op::Create,
            path: "/w/binary".into(),
            bytes: vec![0, 255],
            ..append("binary")
        })?,
        Reply {
            bytes: vec![0, 255],
            revision: 1,
        }
    );
    Ok(())
}

#[test]
fn guard_before_delivery() -> ResultTest {
    let link = Arc::new(Link::default());
    let os = Os::create_lite(options(link.clone()))?;
    let session = os.mount()?;
    let request = Request {
        bytes: vec![0; 4],
        ..append("a")
    };
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Oversize);
    assert_eq!(session.execute(&request), Err(Error::Limit));
    assert_eq!(
        session.execute(&request)?,
        Reply {
            bytes: vec![0; 4],
            revision: 1
        }
    );
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Rebind);
    assert_eq!(session.execute(&request), Err(Error::Denied));
    assert_eq!(os.fs.read_file(b"log", None)?, b"private");
    Ok(())
}

#[test]
fn resume_in_order_from_worker_receipts() -> ResultTest {
    let link = Arc::new(Link::default());
    let batch = [
        append("one"),
        Request {
            path: "/w/b".into(),
            ..append("two")
        },
    ];
    let owner = Os::create_lite(options(link.clone()))?;
    let first = owner.mount()?;
    *link.fault.lock().map_err(|_| Error::Unavailable)? = Some(Fault::Disconnect);
    assert_eq!(first.bulk(&batch), Err(Error::Unavailable));
    let peer = Os::create_lite(options(link.clone()))?;
    let next = peer.mount()?;
    assert_eq!(first.execute(&append("one")), Err(Error::Fenced));
    let replace = Request {
        op: Op::Replace,
        expected_revision: Some(1),
        bytes: b"B".to_vec(),
        ..append("peer")
    };
    let current = Reply {
        bytes: b"B".to_vec(),
        revision: 2,
    };
    assert_eq!(next.execute(&replace)?, current);
    let original = Reply {
        bytes: b"A".to_vec(),
        revision: 1,
    };
    assert_eq!(next.bulk(&batch)?, [original.clone(), original]);
    assert_eq!(
        *link.delivered.lock().map_err(|_| Error::Unavailable)?,
        ["one", "one", "peer", "one", "two"]
    );
    assert_eq!(
        next.execute(&Request {
            id: "stale".into(),
            ..replace.clone()
        }),
        Err(Error::Conflict)
    );
    assert_eq!(
        next.execute(&Request {
            bytes: b"X".to_vec(),
            ..replace
        }),
        Err(Error::Conflict)
    );
    let cut = append("cut");
    link.workspace
        .0
        .lock()
        .map_err(|_| Error::Unavailable)?
        .journal
        .insert(cut.id.clone(), (cut.clone(), Err(Error::Uncertain)));
    assert_eq!(next.execute(&cut), Err(Error::Uncertain));
    assert_eq!(next.execute(&append("fresh")), Err(Error::Uncertain));
    assert_eq!(
        next.execute(&Request {
            op: Op::Read,
            bytes: vec![],
            ..append("read")
        })?,
        current
    );
    Ok(())
}
