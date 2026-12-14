//! Reclaim a live workspace and recover the first append after another edit.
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
    let append = Request {
        id: "b".into(),
        path: "/w/log".into(),
        op: Op::Append,
        bytes: b"AB".to_vec(),
        expected_revision: None,
    };
    let original = first.execute(&append)?;
    let os = open()?;
    let next = os.mount()?;
    assert_eq!(first.execute(&append), Err(Error::Fenced));
    next.execute(&Request {
        id: "c".into(),
        bytes: b"C".to_vec(),
        ..append.clone()
    })?;
    let saved = next.execute(&append)?;
    assert_eq!(saved, original);
    let prefix = std::str::from_utf8(&saved.bytes)?;
    assert_eq!((prefix, saved.revision), ("AB", 1));
    let current = next.execute(&Request {
        id: "read".into(),
        op: Op::Read,
        bytes: vec![],
        ..append.clone()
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
    assert_eq!(reader.mount()?.execute(&append), Err(Error::Denied));
    writeln!(
        std::io::stdout(),
        "saved {prefix}, current {latest}, fenced, denied"
    )?;
    Ok(())
}
