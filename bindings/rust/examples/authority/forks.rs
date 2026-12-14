//! Check fork grants, review visibility and owner-only publication.
use std::io::{self, Write};
use zembed::Os;
use zembed::os::files::{Apply, Entry, Mode, Permissions};
use zembed::os::{self, HostError, Limits, Scope};

fn limits(fuel: u64, bytes: u32) -> Limits {
    Limits {
        fuel: Some(fuel),
        memory_bytes: Some(bytes),
        io_bytes: Some(2),
        output_bytes: Some(3),
        pipe_bytes: Some(4),
        network_requests: Some(0),
        timer_ms: Some(0),
    }
}

fn check_grants(branch: &os::View) -> Result<(), HostError> {
    for limits in [
        Limits {
            io_bytes: Some(3),
            ..Default::default()
        },
        Limits {
            output_bytes: Some(4),
            ..Default::default()
        },
        Limits {
            pipe_bytes: Some(5),
            ..Default::default()
        },
    ] {
        assert!(matches!(
            branch.scope(Scope {
                limits,
                ..Default::default()
            }),
            Err(HostError::Limit)
        ));
    }
    let view = branch.scope(Scope {
        limits: limits(50_000, 4 << 20),
        permissions: Some(Permissions {
            read: vec!["/work/a".into()],
            write: vec![],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let low = view.scope(Scope {
        limits: limits(30_000, 3 << 20),
        ..Default::default()
    })?;
    for (scope, fuel, bytes) in [(branch, 50_000, 4 << 20), (&low, 30_000, 3 << 20)] {
        assert!(matches!(
            scope.scope(Scope::default().fuel(fuel + 1)),
            Err(HostError::Limit)
        ));
        assert!(matches!(
            scope.scope(Scope {
                limits: limits(fuel, bytes + 1),
                ..Default::default()
            }),
            Err(HostError::Limit)
        ));
    }
    assert_eq!(low.fs.read_file(b"a", None)?, b"A");
    assert_eq!(low.fs.read_file(b"b", None), Err(HostError::Denied));
    assert!(matches!(
        low.scope(Scope {
            permissions: Some(Permissions {
                read: vec![],
                write: vec!["/work/a".into()],
                ..Default::default()
            }),
            ..Default::default()
        }),
        Err(HostError::Denied)
    ));
    assert_eq!(low.fs.append_file(b"a", b"X"), Err(HostError::Denied));
    assert_eq!(branch.fs.append_file(b"b", b"X"), Err(HostError::Denied));
    branch.fs.append_file(b"a", b"X")?;
    assert_eq!(low.fs.read_file(b"a", None)?, b"AX");
    Ok(())
}

fn check_forks() -> Result<(), HostError> {
    let files = || {
        vec![
            ("/work/a".into(), b"A".to_vec()),
            ("/work/b".into(), b"B".to_vec()),
        ]
    };
    let owner = Os::create_lite(os::Create {
        files: files(),
        limits: limits(50_000, 4 << 20),
        permissions: Some(Permissions {
            read: vec!["/work/a".into(), "/work/b".into()],
            write: vec!["/work/a".into()],
            ..Default::default()
        }),
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    let branch = owner.fork()?;
    check_grants(&branch)?;
    let changes = branch.diff()?;
    assert_eq!(
        changes.entries,
        [Entry {
            path: b"/work/a".to_vec(),
            before: Some(b"A".to_vec()),
            after: Some(b"AX".to_vec()),
        }]
    );
    let other = Os::create_lite(os::Create {
        files: files(),
        permissions: Some(Permissions {
            read: vec!["/work/a".into()],
            write: vec!["/work/b".into()],
            ..Default::default()
        }),
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    let blind = other.fork()?;
    // Even an empty review would reveal whether a blind replacement matched the original.
    assert!(matches!(blind.diff(), Err(HostError::Denied)));
    blind.fs.write_file(b"b", b"B", Mode::Replace)?;
    assert_eq!(blind.fs.read_file(b"b", None), Err(HostError::Denied));
    assert!(matches!(blind.diff(), Err(HostError::Denied)));

    assert_eq!(other.apply(&changes)?, Apply::Conflict);
    assert_eq!(other.fs.read_file(b"a", None)?, b"A");
    assert!(matches!(owner.apply(&changes)?, Apply::Committed { .. }));
    assert_eq!(owner.fs.read_file(b"a", None)?, b"AX");
    assert_eq!(owner.fs.read_file(b"b", None)?, b"B");
    Ok(())
}

pub(super) fn run() -> io::Result<()> {
    check_forks().map_err(io::Error::other)?;
    io::stdout().write_all(
        b"fork ceilings: equal allow, lower allow, raise fuel/memory limit\n\
          fork grants: write a allow, write b deny, restore write deny\n\
          fork review: a A->AX, blind empty deny, blind same bytes deny\n\
          fork apply: foreign conflict A, owner committed AX B\n",
    )
}
