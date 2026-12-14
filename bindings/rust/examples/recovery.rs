//! Transfer a suspended pipeline through stdio on native hosts or in memory on bare Wasm.
#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
use std::io::{self, Read, Write};
use zembed::{
    Os,
    recovery::{Claim, Error, Exchange, MemoryStore, Options, Spawn, Store},
};

fn create() -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(
        &store,
        Options {
            grants: 3,
            ..Options::default()
        },
    )?;
    machine.spawn(Spawn {
        id: "copy",
        name: "pipe",
        stdin: b"AB",
    })?;
    // Release while the downstream cat still owes the second byte.
    for _ in 0..5 {
        machine.step()?;
    }
    assert_eq!(machine.get_job("copy")?.stdout, b"A");
    machine.suspend()?;
    Ok(store.load(machine.id())?.ok_or(Error::NotFound)?.bytes)
}

fn resume(bytes: &[u8]) -> Result<Vec<u8>, Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 3,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, bytes)? else {
        return Err(Error::OwnershipLost);
    };
    let mut machine = Os::restore(&store, options, Claim::Released)?;
    let job = machine.wait("copy")?;
    assert_eq!(job.fuel, 12);
    Ok(job.stdout)
}

#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn main() -> Result<(), Error> {
    use zembed::recovery::{Job, Status};

    let store = MemoryStore::default();
    let mut denied = Os::create_stored(
        &store,
        Options {
            id: "denied",
            ..Options::default()
        },
    )?;
    assert_eq!(
        denied.spawn(Spawn {
            id: "copy",
            name: "cat",
            stdin: b"AB"
        }),
        Err(Error::PermissionDenied)
    );

    let released = create()?;
    let options = Options {
        grants: 3,
        fuel: 5,
        ..Options::default()
    };
    let Exchange::Stored(_) = store.compare_exchange(options.id, None, &released)? else {
        return Err(Error::OwnershipLost);
    };
    assert_eq!(
        Os::restore(
            &store,
            Options {
                grants: 1,
                ..options
            },
            Claim::Released
        )
        .err(),
        Some(Error::PermissionDenied)
    );
    let mut limited = Os::restore(&store, options, Claim::Released)?;
    assert_eq!(
        limited.wait("copy")?,
        Job {
            status: Status::Limited,
            fuel: 5,
            stdout: b"A".to_vec()
        }
    );

    // A separate store can finish the same checkpoint without inheriting the tighter ceiling.
    assert_eq!(resume(&released)?, b"AB");
    Ok(())
}

#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
fn main() -> io::Result<()> {
    let output = match std::env::args().nth(1).as_deref() {
        Some("create") => create(),
        Some("resume") => {
            let mut bytes = Vec::new();
            io::stdin().take(16 << 10).read_to_end(&mut bytes)?;
            resume(&bytes)
        }
        _ => Err(Error::Invalid),
    };
    io::stdout().write_all(&output.map_err(io::Error::other)?)
}
