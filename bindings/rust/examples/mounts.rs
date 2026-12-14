//! Reclaim a live workspace and recover the create receipt after another edit.
#[path = "mounts/worker.rs"]
mod worker;

use std::{io::Write, sync::Arc};
use zembed::{
    Os, os,
    os::mount::{Error, Grants, Mount, Op, Request, Worker},
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let worker = Arc::new(worker::Workspace::default());
    let mount = Mount {
        binding: worker.binding(),
        worker,
        grants: Grants {
            read: true,
            write: true,
            max_bytes: 1024,
        },
    };
    let open = || {
        Os::create_lite(os::Create {
            programs: vec![os::fs()],
            mount: Some(mount.clone()),
            ..Default::default()
        })
    };
    let owner = open()?;
    let first = owner.mount()?;
    let create = Request {
        id: "b".into(),
        path: "/w/log".into(),
        op: Op::Create,
        bytes: b"AB".to_vec(),
        expected_revision: None,
    };
    let original = first.execute(&create)?;
    let os = open()?;
    let next = os.mount()?;
    assert_eq!(first.execute(&create), Err(Error::Fenced));
    assert_eq!(
        next.execute(&Request {
            id: "other".into(),
            ..create.clone()
        }),
        Err(Error::Conflict)
    );
    next.execute(&Request {
        id: "c".into(),
        op: Op::Append,
        bytes: b"C".to_vec(),
        ..create.clone()
    })?;
    let saved = next.execute(&create)?;
    assert_eq!(saved, original);
    let prefix = std::str::from_utf8(&saved.bytes)?;
    assert_eq!((prefix, saved.revision), ("AB", 1));
    let current = next.execute(&Request {
        id: "read".into(),
        op: Op::Read,
        bytes: vec![],
        ..create.clone()
    })?;
    let latest = std::str::from_utf8(&current.bytes)?;
    assert_eq!((latest, current.revision), ("ABC", 2));
    let reader = os.scope(os::Scope {
        mount: Some(Grants {
            write: false,
            ..mount.grants
        }),
        ..Default::default()
    })?;
    assert_eq!(reader.mount()?.execute(&create), Err(Error::Denied));
    writeln!(
        std::io::stdout(),
        "saved {prefix}, current {latest}, fenced, denied"
    )?;
    Ok(())
}
