//! Exercise the native stored owner through real head exchanges and a lost commit reply.
use zembed::{
    Os,
    recovery::{Claim, Error, Exchange, Head, Job, MemoryStore, Options, Spawn, Status, Store},
};

const COPY: Spawn<'static> = Spawn {
    id: "copy",
    name: "pipe",
    stdin: b"AB",
};

#[test]
fn released_pipeline_keeps_its_charge_and_receipt() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 3,
        ..Options::default()
    };
    let mut machine = Os::create_stored(&store, options)?;
    assert_eq!(machine.id(), "default");
    assert_eq!(
        Os::create_stored(&store, options).err(),
        Some(Error::OwnershipLost)
    );
    machine.spawn(COPY)?;
    assert_eq!(machine.spawn(COPY), Err(Error::Busy));
    assert_eq!(machine.wait("other"), Err(Error::NotFound));
    for _ in 0..5 {
        machine.step()?;
    }
    let checkpoint = Job {
        status: Status::Running,
        fuel: 5,
        stdout: b"A".to_vec(),
    };
    assert_eq!(machine.get_job("copy")?, checkpoint);
    machine.suspend()?;
    assert_eq!(machine.step(), Err(Error::OwnershipLost));
    assert_eq!(machine.get_job("copy"), Err(Error::OwnershipLost));
    assert_eq!(
        Os::restore(&store, Options::default(), Claim::Released).err(),
        Some(Error::PermissionDenied)
    );

    let mut owner = Os::restore(&store, options, Claim::Released)?;
    assert_eq!(owner.get_job("copy")?, checkpoint);
    assert_eq!(
        Os::restore(&store, options, Claim::Released).err(),
        Some(Error::Busy)
    );
    let receipt = owner.wait("copy")?;
    assert_eq!(receipt.status, Status::Exited);
    assert_eq!(receipt.stdout, b"AB");
    assert!(receipt.fuel > checkpoint.fuel);
    assert_eq!(owner.wait("copy")?, receipt);
    assert_eq!(owner.spawn(COPY), Err(Error::Busy));
    let mut reader = Os::restore(&store, options, Claim::Released)?;
    assert_eq!(owner.get_job("copy"), Err(Error::OwnershipLost));
    assert_eq!(reader.wait("copy")?, receipt);
    let mut next = Os::restore(&store, options, Claim::Released)?;
    assert_eq!(reader.wait("copy"), Err(Error::OwnershipLost));
    assert_eq!(next.wait("copy")?, receipt);
    Ok(())
}

#[test]
fn takeover_fences_old_publications_and_retains_cancellation() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options {
        id: "named",
        grants: 1,
        ..Options::default()
    };
    let mut stale = Os::create_stored(&store, options)?;
    assert_eq!(
        Os::restore(&store, Options::default(), Claim::Takeover).err(),
        Some(Error::NotFound)
    );
    assert_eq!(stale.spawn(COPY), Err(Error::PermissionDenied));
    stale.spawn(Spawn {
        name: "cat",
        ..COPY
    })?;
    let mut owner = Os::restore(&store, options, Claim::Takeover)?;
    assert_eq!(stale.step(), Err(Error::OwnershipLost));
    assert_eq!(stale.wait("copy"), Err(Error::OwnershipLost));
    owner.cancel()?;
    assert_eq!(
        owner.wait("copy")?,
        Job {
            status: Status::Cancelled,
            fuel: 0,
            stdout: vec![]
        }
    );
    Ok(())
}

// Fail after the real store accepts the first reservation, before the owner can advance.
#[derive(Default)]
struct LostReply(MemoryStore);

impl Store for LostReply {
    fn load(&self, id: &str) -> Result<Option<Head>, Error> {
        self.0.load(id)
    }

    fn compare_exchange(
        &self,
        id: &str,
        expected: Option<u64>,
        bytes: &[u8],
    ) -> Result<Exchange, Error> {
        match self.0.compare_exchange(id, expected, bytes)? {
            Exchange::Stored(3) => Err(Error::Storage),
            token => Ok(token),
        }
    }
}

#[test]
fn lost_reservation_consumes_the_last_fuel() -> Result<(), Error> {
    let store = LostReply::default();
    let options = Options {
        grants: 3,
        fuel: 1,
        ..Options::default()
    };
    let mut machine = Os::create_stored(&store, options)?;
    machine.spawn(COPY)?;
    assert_eq!(machine.step(), Err(Error::Storage));
    assert_eq!(machine.get_job("copy"), Err(Error::OwnershipLost));
    assert_eq!(
        Os::restore(&store, options, Claim::Released).err(),
        Some(Error::Busy)
    );
    let mut owner = Os::restore(
        &store,
        Options {
            fuel: 100,
            ..options
        },
        Claim::Takeover,
    )?;
    assert_eq!(
        owner.wait("copy")?,
        Job {
            status: Status::Limited,
            fuel: 1,
            stdout: vec![]
        }
    );
    Ok(())
}

#[test]
fn invalid_names_commands_and_heads_do_not_publish() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options::default();
    for id in ["", "a\0", "a/b", &"x".repeat(65)] {
        assert_eq!(
            Os::create_stored(&store, Options { id, ..options }).err(),
            Some(Error::Invalid)
        );
    }
    let mut machine = Os::create_stored(&store, options)?;
    let saved = store.load(machine.id())?.ok_or(Error::NotFound)?;
    assert_eq!(machine.spawn(COPY), Err(Error::PermissionDenied));
    assert_eq!(
        machine.spawn(Spawn { name: "js", ..COPY }),
        Err(Error::NotCheckpointable)
    );
    assert_eq!(
        machine.spawn(Spawn { id: "x\0", ..COPY }),
        Err(Error::Invalid)
    );
    assert_eq!(
        machine.spawn(Spawn {
            stdin: &[0; 4097],
            ..COPY
        }),
        Err(Error::Invalid)
    );
    assert_eq!(store.load(machine.id())?, Some(saved));

    let bad = MemoryStore::default();
    assert_eq!(
        bad.compare_exchange(machine.id(), None, b"bad")?,
        Exchange::Stored(1)
    );
    assert_eq!(
        Os::restore(&bad, options, Claim::Takeover).err(),
        Some(Error::Storage)
    );
    assert_eq!(bad.load(machine.id())?.ok_or(Error::NotFound)?.token, 1);
    Ok(())
}
