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
            ..Grants::new(1024)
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
    live_python(mount.grants)
}

fn live_python(grants: Grants) -> Result<(), Box<dyn std::error::Error>> {
    let worker = Arc::new(worker::Workspace::default());
    let os = Os::create_lite(os::Create {
        programs: vec![os::fs(), os::sh(), os::python()],
        mount: Some(Mount {
            binding: worker.binding(),
            worker: worker.clone(),
            grants,
        }),
        ..Default::default()
    })?;
    let reader = os.scope(os::Scope {
        mount: Some(Grants {
            write: false,
            ..grants
        }),
        ..Default::default()
    })?;
    let write = "python -c \"open('/w/log','w').write('ab')\"";
    let denied = reader.sh.exec(write)?;
    assert_eq!(denied.exit_code, 1);
    assert_eq!(denied.stderr, b"PermissionError\n");
    let private = os
        .sh
        .exec("python -c \"open('log','w').write('P')\"; cat log")?;
    assert_eq!(private.stdout, b"P");
    {
        let mut state = worker.0.lock().map_err(|_| Error::Unavailable)?;
        assert_eq!((state.epoch, state.calls), (0, 0));
        state.race = true;
    }
    // The peer creates B before the missing read returns. Create must not overwrite it.
    let conflict = format!("{write}; printf X >> /w/log");
    assert_eq!(
        os.sh.exec(conflict.as_str()),
        Err(os::HostError::Mount(Error::Conflict))
    );
    {
        let mut state = worker.0.lock().map_err(|_| Error::Unavailable)?;
        assert_eq!((state.epoch, state.calls), (1, 2));
        let file = state.files.remove("/w/log").ok_or(Error::NotFound)?;
        assert_eq!(file.bytes, b"B");
        assert_eq!(file.revision, 1);
        state.race = false;
    }
    assert_eq!(os.sh.exec(write)?.exit_code, 0);
    {
        let mut state = worker.0.lock().map_err(|_| Error::Unavailable)?;
        assert_eq!((state.epoch, state.calls), (2, 5));
        let file = state.files.get("/w/log").ok_or(Error::NotFound)?;
        assert_eq!(file.bytes, b"ab");
        assert_eq!(file.revision, 2);
        state.race = true;
    }

    let source = format!(
        "printf A >> /w/log; {write}; cat /w/log; python3 -c \"open('/w/log','a').write('c')\n\
         print(open('/w/log').read())\"; cat /w/log log"
    );
    let result = os.sh.exec(source.as_str())?;
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.stderr, b"");
    assert_eq!(result.stdout, b"BabBabc\nBabcP");
    {
        let mut state = worker.0.lock().map_err(|_| Error::Unavailable)?;
        assert_eq!((state.epoch, state.calls), (3, 14));
        let file = state.files.get("/w/log").ok_or(Error::NotFound)?;
        assert_eq!(file.bytes, b"Babc");
        assert_eq!(file.revision, 8);
        state.lose_write = true;
    }
    let lost = "python -c \"open('/w/log','a').write('d')\"; printf X >> /w/log";
    assert_eq!(
        os.sh.exec(lost),
        Err(os::HostError::Mount(Error::Unavailable))
    );
    let state = worker.0.lock().map_err(|_| Error::Unavailable)?;
    assert_eq!((state.epoch, state.calls), (4, 16));
    let file = state.files.get("/w/log").ok_or(Error::NotFound)?;
    assert_eq!(file.bytes, b"Babcd");
    assert_eq!(file.revision, 10);
    writeln!(
        std::io::stdout(),
        "{}\n{}@{}, {} claims, {} calls",
        std::str::from_utf8(&result.stdout)?,
        std::str::from_utf8(&file.bytes)?,
        file.revision,
        state.epoch,
        state.calls
    )?;
    Ok(())
}
