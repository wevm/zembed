//! Exercise the public Rust Os and the local journal on the real Nanocode adapter.
mod driver;

use driver::{CAPS, Owner, Result};
use std::sync::Arc;
use zembed::{
    Os,
    os::{
        self,
        mount::{Binding, Error, Grants, Mount, Op, Request, Session},
    },
};
use zembed_nanocode::Workspace;

fn open(owner: &Owner, fresh: bool) -> Result<Os> {
    let binding = Binding {
        tenant: "bench".into(),
        provider: "nanocode".into(),
        workspace: "live".into(),
        incarnation: "one".into(),
    };
    let grants = Grants {
        read: true,
        write: true,
        ..Grants::new(4096)
    };
    let worker = Workspace::new(
        owner.store.clone(),
        binding.clone(),
        CAPS,
        grants,
        owner.path.clone(),
    );
    if fresh {
        std::fs::create_dir(&owner.path)?;
        worker.provision()?;
    }
    Ok(Os::create_lite(os::Create {
        programs: vec![os::fs()],
        mount: Some(Mount {
            binding,
            grants,
            worker: Arc::new(worker),
        }),
        ..os::Create::default()
    })?)
}

fn connect(os: &Os) -> Result<Session<'_>> {
    Ok(os.mount()?)
}

fn edit(session: &Session<'_>, revision: u32, bytes: &[u8]) -> Result<Option<Vec<u8>>> {
    // Each payload label names one distinct effect, including the stale write.
    let label = bytes.first().ok_or("empty payload")?;
    let request = Request {
        id: format!("edit-{label}"),
        path: "/w/file".into(),
        op: if revision == 0 {
            Op::Append
        } else {
            Op::Replace
        },
        bytes: bytes.into(),
        expected_revision: (revision != 0).then_some(revision),
    };
    match session.execute(&request) {
        Ok(reply) => {
            assert_eq!(reply.revision, revision + 1);
            Ok(Some(reply.bytes))
        }
        Err(Error::Conflict) => Ok(None),
        Err(error) => Err(error.into()),
    }
}

fn read(session: &Session<'_>, pass: u32, revision: u32, bytes: &[u8]) -> Result<()> {
    // A repeated ID would serve a receipt instead of reading the current file.
    let reply = session.execute(&Request {
        id: format!("read-{pass}"),
        path: "/w/file".into(),
        op: Op::Read,
        bytes: Vec::new(),
        expected_revision: None,
    })?;
    assert_eq!(reply.revision, revision);
    assert_eq!(reply.bytes, bytes);
    Ok(())
}

fn resume(session: &Session<'_>, revision: u32, bytes: &[u8]) -> Result<()> {
    assert_eq!(edit(session, revision, bytes)?.as_deref(), Some(bytes));
    Ok(())
}

fn main() -> Result<()> {
    driver::run()
}
