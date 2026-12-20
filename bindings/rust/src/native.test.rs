//! Claim private volumes and edit receipts in a memory store across owners.
#[path = "support.test.rs"]
mod support;

use support::{Block, wait};
use zembed::{
    Error, Output, Sandbox,
    sandbox::{
        self, Create, HostError, Scope, Store,
        files::{Commit, EditRequest, File, Mode, Permissions, Version},
    },
};

fn stored(store: &Store) -> Create {
    Create {
        store: Some(store.clone()),
        ..Default::default()
    }
}

#[test]
fn a_store_claims_only_the_selected_machine() -> Result<(), HostError> {
    // The sequence follows the TypeScript suite's memory store claims.
    let store = Store::memory()?;
    let work = || Create {
        id: Some("work".into()),
        tools: vec![sandbox::fs()],
        ..stored(&store)
    };
    assert!(matches!(
        Sandbox::create(Create {
            id: Some("work".into()),
            ..Default::default()
        }),
        Err(HostError::Unsupported)
    ));
    assert!(matches!(
        Sandbox::create(Create {
            id: Some(String::new()),
            ..stored(&store)
        }),
        Err(HostError::Unsupported)
    ));
    assert!(matches!(
        Sandbox::restore(Create {
            files: vec![("/work/a".into(), b"a".to_vec())],
            ..stored(&store)
        }),
        Err(HostError::Unsupported)
    ));
    assert!(matches!(
        Sandbox::restore(Create::default()),
        Err(HostError::Unsupported)
    ));
    assert!(matches!(
        Sandbox::create_lite(Create {
            tools: vec![sandbox::javascript()],
            ..stored(&store)
        }),
        Err(HostError::Unsupported)
    ));
    let os = Sandbox::create_lite(work())?;
    assert_eq!(os.id.as_deref(), Some("work"));
    assert!(matches!(
        Sandbox::restore(stored(&store)),
        Err(HostError::NotFound)
    ));
    assert!(matches!(
        Sandbox::create(work()),
        Err(HostError::AlreadyExists)
    ));
    os.fs.write_file(b"log", &[255], Mode::Create).block()?;
    os.scope(Scope::default())?
        .fs
        .append_file(b"log", b"A")
        .block()?;
    os.close();
    assert_eq!(
        os.fs.read_file(b"log", None).block(),
        Err(HostError::Closed)
    );
    let next = Sandbox::restore_lite(work())?;
    assert_eq!(next.id.as_deref(), Some("work"));
    assert_eq!(next.fs.read_file(b"log", None).block()?, [255, 65]);
    let other = Sandbox::create(stored(&store))?;
    assert_eq!(other.id.as_deref(), Some("default"));
    assert_eq!(
        other.fs.read_file(b"log", None).block(),
        Err(HostError::NotFound)
    );
    Ok(())
}

#[test]
fn a_retry_replays_only_the_exact_last_edit() -> Result<(), HostError> {
    // The sequence follows the TypeScript suite's receipt replay.
    let store = Store::memory()?;
    let os = Sandbox::create(Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        ..stored(&store)
    })?;
    let file = os.fs.read_text("log", None).block()?.file;
    let request = |sequence| {
        Some(EditRequest {
            stream: "a",
            sequence,
        })
    };
    let edit = |owner: &Sandbox, new_text, sequence| {
        owner
            .fs
            .edit_with_request(&file, "A", new_text, false, request(sequence))
            .block()
    };
    let result = edit(&os, "B", 1)?;
    assert!(matches!(result, Commit::Committed { .. }));
    let bare = Permissions {
        read: Some(vec![]),
        write: Some(vec![]),
        ..Default::default()
    };
    assert!(matches!(
        Sandbox::restore(Create {
            permissions: Some(bare),
            ..stored(&store)
        }),
        Err(HostError::Denied)
    ));
    os.fs.append_file(b"log", b"C").block()?;
    let next = Sandbox::restore(stored(&store))?;
    assert_eq!(
        os.fs.read_text("log", None).block(),
        Err(HostError::OwnershipLost)
    );
    assert_eq!(edit(&os, "B", 1), Err(HostError::OwnershipLost));
    let denied = next.scope(Scope {
        permissions: Some(Permissions {
            read: Some(vec!["/work".into()]),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        denied
            .fs
            .edit_with_request(&file, "A", "B", false, request(1))
            .block(),
        Err(HostError::Denied)
    );
    assert_eq!(edit(&next, "B", 1)?, result);
    assert_eq!(edit(&next, "D", 1), Err(HostError::Mismatch));
    assert_eq!(edit(&next, "B", 3), Err(HostError::Gap));
    assert_eq!(edit(&next, "B", 2)?, Commit::Conflict);
    let last = Sandbox::restore(stored(&store))?;
    assert_eq!(edit(&last, "B", 1), Err(HostError::Retired));
    assert_eq!(edit(&last, "B", 2)?, Commit::Conflict);
    assert_eq!(last.fs.read_text("log", None).block()?.text, "BC");
    Ok(())
}

#[test]
fn a_saved_observation_survives_restore() -> Result<(), HostError> {
    let store = Store::memory()?;
    let os = Sandbox::create(Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        ..stored(&store)
    })?;
    let read = os.fs.read_text("log", None).block()?.file;
    let (incarnation, revision) = read.version.stored().ok_or(HostError::Unsupported)?;
    let saved = (read.path.clone(), read.start_byte, read.end_byte);
    drop(os);
    let next = Sandbox::restore(stored(&store))?;
    let file = File {
        path: saved.0,
        version: Version::from_stored(incarnation, revision),
        start_byte: saved.1,
        end_byte: saved.2,
        whole: true,
    };
    assert_eq!(file, read);
    assert!(matches!(
        next.fs.edit(&file, "A", "B", false).block()?,
        Commit::Committed { .. }
    ));
    // The rebuilt observation is now stale.
    assert_eq!(
        next.fs.edit(&file, "B", "C", false).block()?,
        Commit::Conflict
    );
    assert_eq!(next.fs.read_text("log", None).block()?.text, "B");
    Ok(())
}

#[test]
fn checkpoint_fences_the_old_owner_and_a_stale_reply() -> Result<(), Box<dyn std::error::Error>> {
    let store = Store::memory()?;
    let first = Sandbox::create(stored(&store))?;
    let mut cell = first
        .js
        .spawn("await tools.build(); await tools.fs.appendFile('log', 'P')")?;
    let id = wait(cell.next())?
        .and_then(|state| state.pending.first())
        .ok_or("missing build")?
        .id();
    let saved = cell.checkpoint()?;
    let next = Sandbox::restore(stored(&store))?;
    assert_eq!(cell.checkpoint(), Err(Error::OwnershipLost));
    assert_eq!(wait(cell.next()), Err(Error::OwnershipLost));

    let mut resumed = next.js.restore_checkpoint(&saved, &[])?;
    resumed.resolve(id, true)?;
    assert!(wait(resumed.next())?.is_none());
    assert!(matches!(
        next.js.restore_checkpoint(&saved, &[]),
        Err(Error::StaleSnapshot(_))
    ));
    assert_eq!(next.fs.read_file(b"log", None).block()?, b"P");
    Ok(())
}

#[test]
fn a_stored_machine_keeps_its_grants() -> Result<(), HostError> {
    let store = Store::memory()?;
    let scoped = || Create {
        cwd: Some("/work/out".into()),
        files: vec![("/work/out/log".into(), b"A".to_vec())],
        permissions: Some(Permissions {
            read: Some(vec!["/work".into()]),
            write: Some(vec!["/work/out".into()]),
            ..Default::default()
        }),
        ..stored(&store)
    };
    let os = Sandbox::create(scoped())?;
    let capabilities = os.capabilities().clone();
    assert_eq!(capabilities.cwd.as_deref(), Some("/work/out"));
    assert_eq!(
        capabilities.permissions,
        Some(sandbox::files::Roots {
            read: vec!["/work".into()],
            write: vec!["/work/out".into()],
        })
    );
    assert_eq!(os.fs.read_text("log", None).block()?.text, "A");
    os.fs.append_file(b"log", b"B").block()?;
    drop(os);
    assert!(matches!(
        Sandbox::restore(stored(&store)),
        Err(HostError::Denied)
    ));
    let next = Sandbox::restore(Create {
        files: vec![],
        ..scoped()
    })?;
    assert_eq!(next.capabilities(), &capabilities);
    assert_eq!(next.fs.read_text("log", None).block()?.text, "AB");
    let invalid = Sandbox::create(Create {
        id: Some("other".into()),
        permissions: Some(Permissions {
            read: Some(vec![String::new()]),
            ..Default::default()
        }),
        ..stored(&store)
    });
    assert!(matches!(invalid, Err(HostError::InvalidPath)));
    Ok(())
}

#[test]
fn a_restore_preserves_the_suffix_across_leaf_splits() -> Result<(), HostError> {
    // The sizes follow the TypeScript suite: about 1 MiB of three-byte scalars.
    let store = Store::memory()?;
    let tail = "雪\n".repeat(270_000);
    let os = Sandbox::create(Create {
        files: vec![("/work/log".into(), format!("A\n{tail}").into_bytes())],
        ..stored(&store)
    })?;
    for _ in 0..10 {
        let file = os.fs.read_text("log", Some((1, 1))).block()?.file;
        assert!(matches!(
            os.fs.edit(&file, "A", "AX", false).block()?,
            Commit::Committed { .. }
        ));
        os.fs.append_file(b"log", b"!").block()?;
    }
    let next = Sandbox::restore(stored(&store))?;
    let bytes = next.fs.read_file(b"log", None).block()?;
    let expected = format!("A{}\n{tail}{}", "X".repeat(10), "!".repeat(10));
    assert!(bytes == expected.as_bytes());
    assert_eq!(
        next.fs
            .read_text("log", Some((270_002, u32::MAX)))
            .block()?
            .text,
        "!!!!!!!!!!"
    );
    Ok(())
}

#[test]
fn a_guest_version_names_the_stored_incarnation() -> Result<(), Box<dyn std::error::Error>> {
    let store = Store::memory()?;
    let os = Sandbox::create(Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        ..stored(&store)
    })?;
    let read = wait(
        os.js
            .exec("text((await tools.fs.readText('log')).file.version)"),
    )?;
    let [Output::Text(token)] = read.output.as_slice() else {
        return Err(format!("expected one version: {read:?}").into());
    };
    let (incarnation, revision) = token.split_once(':').ok_or("expected a revision")?;
    assert_eq!(incarnation.len(), 32);
    assert!(incarnation.bytes().all(|b| b.is_ascii_hexdigit()));
    assert!(revision.parse::<u32>().is_ok());
    drop(os);
    // The incarnation outlives the owner, so a guest's saved observation still applies.
    let next = Sandbox::restore(stored(&store))?;
    let edit = |version: &str| {
        format!(
            "const file = {{ path: '/work/log', version: '{version}', whole: true,
              startByte: 0, endByte: 1 }}
            text((await tools.fs.edit(file, {{ oldText: 'A', newText: 'B' }})).status)"
        )
    };
    let forged = format!("{}:{revision}", "0".repeat(32));
    for (version, status) in [(forged.as_str(), "conflict"), (token, "committed")] {
        let result = wait(next.js.exec(&edit(version)))?;
        assert_eq!(result.output, [Output::Text(status.into())]);
    }
    assert_eq!(next.fs.read_text("log", None).block()?.text, "B");
    Ok(())
}
