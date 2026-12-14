//! Exercise the native stored owner through real head exchanges and a lost commit reply.
use zembed::{
    Call, Event, Os, Output, json,
    recovery::{
        AcceptBatch, AcceptEffect, AcceptPythonFile, AdvanceBatch, Batch, BatchCall, BatchReply,
        Cell, CheckpointBatch, CheckpointCell, Claim, Error, Exchange, Head, Job, MemoryStore,
        Options, Phase, PythonFile, PythonFileKind, PythonFilePhase, PythonFileStatus,
        RecordEffect, RecordPythonFile, RecordReply, SavedCall, Scope, Spawn, SpawnPythonFiles,
        SpawnScript, Status, Store,
    },
};

const COPY: Spawn<'static> = Spawn {
    id: "copy",
    name: "pipe",
    stdin: b"AB",
};

const PYTHON: SpawnScript<'static> = SpawnScript {
    id: "calc",
    name: "python",
    source: b"x = 40\nprint(x + 2)",
};
const SH: SpawnScript<'static> = SpawnScript {
    id: "greet",
    name: "sh",
    source: b"printf hi | cat",
};

const FILES: SpawnPythonFiles<'static> = SpawnPythonFiles {
    id: "copy",
    binding: [7; 32],
    read: true,
    write: false,
    source: "print(open('log').read())",
};
const READ: AcceptPythonFile<'static> = AcceptPythonFile {
    id: FILES.id,
    binding: FILES.binding,
    call: 1,
    kind: PythonFileKind::Read,
    path: "log",
    data: b"",
};
const RESULT: RecordPythonFile<'static> = RecordPythonFile {
    id: FILES.id,
    binding: FILES.binding,
    call: 1,
    status: PythonFileStatus::Ok,
    data: b"AB",
};

#[test]
fn python_file_jobs_require_both_grants_and_cannot_fork() -> Result<(), Error> {
    for grants in [4, 16] {
        let store = MemoryStore::default();
        let mut owner = Os::create_stored(
            &store,
            Options {
                grants,
                ..Options::default()
            },
        )?;
        assert_eq!(
            owner.spawn_python_files(FILES),
            Err(Error::PermissionDenied)
        );
    }
    let store = MemoryStore::default();
    let options = Options {
        grants: 20,
        ..Options::default()
    };
    let mut owner = Os::create_stored(&store, options)?;
    assert_eq!(
        owner.spawn_python_files(SpawnPythonFiles {
            binding: [0; 32],
            ..FILES
        }),
        Err(Error::Invalid)
    );
    owner.spawn_python_files(FILES)?;
    assert_eq!(owner.get_python_file(FILES.id)?, None);
    assert_eq!(
        owner
            .fork(Options {
                id: "child",
                ..options
            })
            .err(),
        Some(Error::NotCheckpointable)
    );
    assert_eq!(store.load("child")?, None);
    Ok(())
}

#[test]
fn python_file_requires_exact_approval() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 20,
        ..Options::default()
    };
    let mut owner = Os::create_stored(&store, options)?;
    owner.spawn_python_files(FILES)?;
    assert_eq!(owner.wait(FILES.id), Err(Error::Busy));
    let request = PythonFile {
        binding: FILES.binding,
        call: 1,
        kind: PythonFileKind::Read,
        path: "log".into(),
        data: vec![],
        phase: PythonFilePhase::Intent,
    };
    assert_eq!(owner.get_python_file(FILES.id)?.as_ref(), Some(&request));
    let head = store.load(owner.id())?;
    assert_eq!(owner.step(), Err(Error::Busy));
    assert_eq!(
        owner.accept_python_file(AcceptPythonFile {
            id: "other",
            ..READ
        }),
        Err(Error::NotFound)
    );
    for wrong in [
        AcceptPythonFile {
            binding: [8; 32],
            ..READ
        },
        AcceptPythonFile { call: 2, ..READ },
        AcceptPythonFile {
            kind: PythonFileKind::Append,
            ..READ
        },
        AcceptPythonFile {
            path: "other",
            ..READ
        },
    ] {
        assert_eq!(
            owner.accept_python_file(wrong),
            Err(Error::PermissionDenied)
        );
    }
    assert_eq!(store.load(owner.id())?, head);
    owner.accept_python_file(READ)?;
    assert_eq!(
        owner.get_python_file(FILES.id)?,
        Some(PythonFile {
            phase: PythonFilePhase::Accepted,
            ..request
        })
    );
    assert_eq!(owner.accept_python_file(READ), Err(Error::Busy));
    Ok(())
}

#[test]
fn python_file_receipts_do_not_cross_calls() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 20,
        ..Options::default()
    };
    let mut owner = Os::create_stored(&store, options)?;
    owner.spawn_python_files(SpawnPythonFiles {
        write: true,
        source: "open('log', 'a').write('B')\nprint(open('log').read())",
        ..FILES
    })?;
    let append = AcceptPythonFile {
        kind: PythonFileKind::Append,
        ..READ
    };
    let first = RecordPythonFile {
        data: b"",
        ..RESULT
    };
    assert_eq!(owner.wait(FILES.id), Err(Error::Busy));
    owner.accept_python_file(append)?;
    owner.record_python_file(first)?;
    assert_eq!(owner.record_python_file(first), Err(Error::Busy));
    assert_eq!(owner.wait(FILES.id), Err(Error::Busy));
    let second = AcceptPythonFile {
        call: 2,
        data: b"B",
        ..append
    };
    assert_eq!(
        owner.accept_python_file(AcceptPythonFile {
            data: b"A",
            ..second
        }),
        Err(Error::PermissionDenied)
    );
    owner.accept_python_file(second)?;
    assert_eq!(
        owner.record_python_file(first),
        Err(Error::PermissionDenied)
    );
    owner.record_python_file(RecordPythonFile { call: 2, ..first })?;
    assert_eq!(owner.wait(FILES.id), Err(Error::Busy));
    owner.accept_python_file(AcceptPythonFile { call: 3, ..READ })?;
    let result = RecordPythonFile { call: 3, ..RESULT };
    let accepted = store.load(owner.id())?;
    assert_eq!(
        owner.record_python_file(RecordPythonFile { call: 2, ..RESULT }),
        Err(Error::PermissionDenied)
    );
    assert_eq!(
        owner.record_python_file(RecordPythonFile {
            data: &[0xff],
            ..result
        }),
        Err(Error::Invalid)
    );
    assert_eq!(store.load(owner.id())?, accepted);
    owner.record_python_file(result)?;
    let mut restored = Os::restore_stored(&store, options, Claim::Takeover)?;
    assert_eq!(restored.get_python_file(FILES.id)?, None);
    let job = restored.wait(FILES.id)?;
    assert_eq!(job.status, Status::Exited);
    assert_eq!(job.stdout, b"AB\n");
    Ok(())
}

#[test]
fn takeover_fences_python_file_dispatch_and_settlement() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options {
        grants: 20,
        ..Options::default()
    };
    let mut stale = Os::create_stored(&store, options)?;
    stale.spawn_python_files(FILES)?;
    assert_eq!(stale.wait(FILES.id), Err(Error::Busy));
    let mut owner = Os::restore_stored(&store, options, Claim::Takeover)?;
    assert_eq!(stale.accept_python_file(READ), Err(Error::OwnershipLost));
    owner.accept_python_file(READ)?;
    let mut successor = Os::restore_stored(&store, options, Claim::Takeover)?;
    assert_eq!(owner.record_python_file(RESULT), Err(Error::OwnershipLost));
    assert_eq!(successor.get_job(FILES.id)?.status, Status::Failed);
    assert_eq!(successor.get_python_file(FILES.id)?, None);
    Ok(())
}

const JS: Options<'static> = Options {
    id: "default",
    grants: 16,
    fuel: 1,
};
const ANSWER: RecordEffect<'static> = RecordEffect {
    id: "copy",
    call: 1,
    reply: b"AB",
};

fn append(snapshot: &[u8]) -> CheckpointCell<'_> {
    CheckpointCell {
        id: "copy",
        call: 1,
        tool: "append",
        snapshot,
        arguments: b"\"B\"",
    }
}

#[test]
fn substituted_effects_never_publish() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let snapshot = os.js.spawn("text(await tools.append('B'))")?.snapshot()?;
    let request = append(&snapshot);
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(&store, JS)?;
    machine.checkpoint_cell(request)?;
    let head = store.load(machine.id())?;
    let other = os.js.spawn("text(await tools.append('C'))")?.snapshot()?;
    for substitution in [
        AcceptEffect {
            id: "other",
            ..request
        },
        AcceptEffect { call: 2, ..request },
        AcceptEffect {
            tool: "replace",
            ..request
        },
        AcceptEffect {
            arguments: b"\"C\"",
            ..request
        },
        AcceptEffect {
            arguments: b" \"B\"",
            ..request
        },
        AcceptEffect {
            snapshot: &other,
            ..request
        },
    ] {
        assert_eq!(
            machine.accept_effect(substitution),
            Err(Error::PermissionDenied)
        );
    }
    assert_eq!(store.load(machine.id())?, head);
    Ok(())
}

#[test]
fn recorded_reply_resumes_the_manual_cell_once() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut cell = os.js.spawn("text(await tools.append('B'))")?;
    let pending = Call::Tool {
        id: 1,
        tool: "append".into(),
        input: json!("B"),
        omitted: false,
    };
    assert_eq!(cell.state().pending, std::slice::from_ref(&pending));
    let snapshot = cell.snapshot()?;
    drop(cell);
    let request = append(&snapshot);
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(&store, JS)?;
    machine.checkpoint_cell(request)?;
    let intent = Cell {
        phase: Phase::Intent,
        fuel: 0,
        call: 1,
        tool: "append".into(),
        snapshot: snapshot.clone(),
        arguments: b"\"B\"".to_vec(),
        reply: vec![],
    };
    assert_eq!(machine.get_cell("copy")?, intent);
    machine.accept_effect(request)?;
    assert_eq!(machine.accept_effect(request), Err(Error::Busy));
    machine.record_effect(ANSWER)?;
    let mut owner = Os::restore_stored(&store, JS, Claim::Takeover)?;
    assert_eq!(machine.get_cell("copy"), Err(Error::OwnershipLost));
    assert_eq!(owner.accept_effect(request), Err(Error::Busy));
    assert_eq!(owner.record_effect(ANSWER), Err(Error::Busy));
    let saved = owner.get_cell("copy")?;
    assert_eq!(
        saved,
        Cell {
            phase: Phase::Recorded,
            fuel: 1,
            reply: b"AB".to_vec(),
            ..intent
        }
    );
    let mut resumed = os.js.restore(&saved.snapshot)?;
    assert_eq!(resumed.state().pending, [pending]);
    let state = resumed.resolve(saved.call, String::from_utf8(saved.reply)?)?;
    assert_eq!(state.status, zembed::Status::Done);
    assert_eq!(state.events, [Event::Output(Output::Text("AB".into()))]);
    Ok(())
}

#[test]
fn lost_acceptance_leaves_no_dispatch_or_record_right() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let snapshot = os.js.spawn("text(await tools.append('B'))")?.snapshot()?;
    let request = append(&snapshot);
    let store = LostReply::default();
    let mut machine = Os::create_stored(&store, JS)?;
    machine.checkpoint_cell(request)?;
    assert_eq!(machine.accept_effect(request), Err(Error::Storage));
    assert_eq!(machine.accept_effect(request), Err(Error::OwnershipLost));
    assert_eq!(machine.record_effect(ANSWER), Err(Error::OwnershipLost));
    let mut owner = Os::restore_stored(&store, JS, Claim::Takeover)?;
    assert_eq!(owner.accept_effect(request), Err(Error::Busy));
    assert_eq!(owner.record_effect(ANSWER), Err(Error::Busy));
    assert_eq!(
        owner.get_cell("copy")?,
        Cell {
            phase: Phase::Uncertain,
            fuel: 1,
            call: 1,
            tool: "append".into(),
            snapshot,
            arguments: b"\"B\"".to_vec(),
            reply: vec![]
        }
    );
    Ok(())
}

#[test]
fn cell_bounds_and_grants_apply_before_publication() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut denied = Os::create_stored(
        &store,
        Options {
            id: "denied",
            grants: 15,
            ..JS
        },
    )?;
    let request = append(&[0; 16_384]);
    assert_eq!(
        denied.checkpoint_cell(request),
        Err(Error::PermissionDenied)
    );
    let mut machine = Os::create_stored(&store, Options { grants: 31, ..JS })?;
    let saved = store.load(machine.id())?;
    let oversized = vec![0; 16_385];
    for invalid in [
        append(b""),
        append(&oversized),
        CheckpointCell {
            tool: "a\0",
            ..request
        },
        CheckpointCell { call: 0, ..request },
        CheckpointCell {
            arguments: b"{",
            ..request
        },
        CheckpointCell {
            arguments: &[b'1'; 257],
            ..request
        },
    ] {
        assert_eq!(machine.checkpoint_cell(invalid), Err(Error::Invalid));
    }
    assert_eq!(store.load(machine.id())?, saved);
    let request = CheckpointCell {
        arguments: &[b'1'; 256],
        ..request
    };
    machine.checkpoint_cell(request)?;
    assert_eq!(
        machine.fork(Options { id: "child", ..JS }).err(),
        Some(Error::NotCheckpointable)
    );
    assert_eq!(machine.step(), Err(Error::NotCheckpointable));
    assert_eq!(machine.wait("copy"), Err(Error::NotCheckpointable));
    machine.accept_effect(request)?;
    for reply in [b"".as_slice(), &[0; 513]] {
        assert_eq!(
            machine.record_effect(RecordEffect { reply, ..ANSWER }),
            Err(Error::Invalid)
        );
    }
    machine.record_effect(RecordEffect {
        reply: &[255; 512],
        ..ANSWER
    })?;
    assert_eq!(machine.get_cell("copy")?.reply, [255; 512]);
    Ok(())
}

const PAIR: Options<'static> = Options { fuel: 2, ..JS };
const NEXT: BatchCall<'static> = BatchCall {
    call: 1,
    tool: "next",
    arguments: b"0",
};
const SECOND: BatchCall<'static> = BatchCall { call: 2, ..NEXT };
const REQUEST: CheckpointBatch<'static> = CheckpointBatch {
    id: "copy",
    calls: &[NEXT, SECOND],
    snapshot: b"before",
};
const FIRST_REPLY: RecordReply<'static> = RecordReply {
    id: "copy",
    call: 2,
    reply: b"B",
};
const LAST_REPLY: RecordReply<'static> = RecordReply {
    id: "copy",
    call: 1,
    reply: b"A",
};
const ADVANCE: AdvanceBatch<'static> = AdvanceBatch {
    id: "copy",
    call: 2,
    snapshot: b"after",
};

#[test]
fn ordered_replies_resume_after_the_committed_prefix() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut cell = os.js.spawn(
        "const t = [tools.next(0), tools.next(0)]
         await tools.edit(await Promise.race(t) + (await Promise.all(t)).join(''))",
    )?;
    assert_eq!(
        cell.state().pending,
        [1, 2].map(|id| Call::Tool {
            id,
            tool: "next".into(),
            input: json!(0),
            omitted: false,
        })
    );
    let snapshot = cell.snapshot()?;
    let request = CheckpointBatch {
        snapshot: &snapshot,
        ..REQUEST
    };
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(&store, PAIR)?;
    machine.checkpoint_batch(request)?;
    machine.accept_batch(request)?;
    machine.record_reply(FIRST_REPLY)?;
    machine.record_reply(LAST_REPLY)?;
    cell.resolve(2, "B")?;
    let prefix = cell.snapshot()?;
    machine.advance_batch(AdvanceBatch {
        snapshot: &prefix,
        ..ADVANCE
    })?;
    drop(cell);
    let mut owner = Os::restore_stored(&store, PAIR, Claim::Takeover)?;
    assert_eq!(machine.get_batch("copy"), Err(Error::OwnershipLost));
    let saved = owner.get_batch("copy")?;
    assert_eq!(saved.snapshot, prefix);
    assert_eq!(saved.cursor, 1);
    assert_eq!(saved.phase, Phase::Recorded);
    let mut resumed = os.js.restore(&saved.snapshot)?;
    for r in saved.replies.into_iter().skip(saved.cursor as usize) {
        resumed.resolve(r.call, String::from_utf8(r.reply)?)?;
        owner.advance_batch(AdvanceBatch {
            call: r.call,
            snapshot: &resumed.snapshot()?,
            ..ADVANCE
        })?;
    }
    assert_eq!(
        resumed.state().pending,
        [Call::Tool {
            id: 3,
            tool: "edit".into(),
            input: json!("BAB"),
            omitted: false,
        }]
    );
    assert_eq!(owner.get_batch("copy")?.cursor, 2);
    assert_eq!(owner.advance_batch(ADVANCE), Err(Error::Busy));
    Ok(())
}

#[test]
fn only_the_next_receipt_can_advance_a_complete_batch() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(&store, PAIR)?;
    machine.checkpoint_batch(REQUEST)?;
    assert_eq!(machine.record_reply(FIRST_REPLY), Err(Error::Busy));
    machine.accept_batch(REQUEST)?;
    assert_eq!(machine.accept_batch(REQUEST), Err(Error::Busy));
    assert_eq!(
        machine.record_reply(RecordReply {
            call: 3,
            ..FIRST_REPLY
        }),
        Err(Error::PermissionDenied)
    );
    machine.record_reply(FIRST_REPLY)?;
    assert_eq!(machine.record_reply(FIRST_REPLY), Err(Error::Busy));
    assert_eq!(machine.advance_batch(ADVANCE), Err(Error::Busy));
    machine.record_reply(LAST_REPLY)?;
    assert_eq!(
        machine.advance_batch(AdvanceBatch { call: 1, ..ADVANCE }),
        Err(Error::PermissionDenied)
    );
    machine.advance_batch(ADVANCE)?;
    assert_eq!(
        machine.get_batch("copy")?,
        Batch {
            phase: Phase::Recorded,
            fuel: 2,
            cursor: 1,
            snapshot: b"after".to_vec(),
            calls: [1, 2]
                .map(|call| SavedCall {
                    call,
                    tool: "next".into(),
                    arguments: b"0".to_vec()
                })
                .into(),
            replies: vec![
                BatchReply {
                    call: 2,
                    reply: b"B".to_vec()
                },
                BatchReply {
                    call: 1,
                    reply: b"A".to_vec()
                }
            ],
        }
    );
    Ok(())
}

#[test]
fn incomplete_batches_never_replay_on_takeover() -> Result<(), Error> {
    let store = LostReply::default();
    let mut machine = Os::create_stored(&store, PAIR)?;
    machine.checkpoint_batch(REQUEST)?;
    assert_eq!(machine.accept_batch(REQUEST), Err(Error::Storage));
    assert_eq!(machine.accept_batch(REQUEST), Err(Error::OwnershipLost));
    let mut owner = Os::restore_stored(&store, PAIR, Claim::Takeover)?;
    assert_eq!(owner.accept_batch(REQUEST), Err(Error::Busy));
    assert_eq!(owner.record_reply(FIRST_REPLY), Err(Error::Busy));
    assert_eq!(owner.get_batch("copy")?.phase, Phase::Uncertain);

    let store = MemoryStore::default();
    let mut stale = Os::create_stored(&store, PAIR)?;
    stale.checkpoint_batch(REQUEST)?;
    stale.accept_batch(REQUEST)?;
    stale.record_reply(FIRST_REPLY)?;
    let mut owner = Os::restore_stored(&store, PAIR, Claim::Takeover)?;
    assert_eq!(stale.record_reply(LAST_REPLY), Err(Error::OwnershipLost));
    assert_eq!(owner.record_reply(LAST_REPLY), Err(Error::Busy));
    assert_eq!(owner.advance_batch(ADVANCE), Err(Error::Busy));
    let saved = owner.get_batch("copy")?;
    assert_eq!(saved.phase, Phase::Uncertain);
    assert_eq!(saved.fuel, 2);
    assert_eq!(
        saved.replies,
        [BatchReply {
            call: 2,
            reply: b"B".to_vec()
        }]
    );
    Ok(())
}

#[test]
fn batch_acceptance_binds_every_call_and_charges_atomically() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut denied = Os::create_stored(
        &store,
        Options {
            id: "denied",
            grants: 15,
            ..PAIR
        },
    )?;
    assert_eq!(
        denied.checkpoint_batch(REQUEST),
        Err(Error::PermissionDenied)
    );
    let mut limited = Os::create_stored(&store, JS)?;
    limited.checkpoint_batch(REQUEST)?;
    let head = store.load(limited.id())?;
    for changed in [
        AcceptBatch {
            id: "other",
            ..REQUEST
        },
        AcceptBatch {
            snapshot: b"changed",
            ..REQUEST
        },
        AcceptBatch {
            calls: &[SECOND, NEXT],
            ..REQUEST
        },
        AcceptBatch {
            calls: &[
                NEXT,
                BatchCall {
                    arguments: b" 0",
                    ..SECOND
                },
            ],
            ..REQUEST
        },
        AcceptBatch {
            calls: &[
                NEXT,
                BatchCall {
                    tool: "other",
                    ..SECOND
                },
            ],
            ..REQUEST
        },
    ] {
        assert_eq!(limited.accept_batch(changed), Err(Error::PermissionDenied));
    }
    assert_eq!(limited.accept_batch(REQUEST), Err(Error::Limited));
    assert_eq!(limited.get_batch("copy")?.phase, Phase::Intent);
    assert_eq!(store.load(limited.id())?, head);
    assert_eq!(
        limited.fork(Options { id: "child", ..JS }).err(),
        Some(Error::NotCheckpointable)
    );
    Ok(())
}

#[test]
fn batch_bounds_fit_the_largest_snapshot_and_all_receipts() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(&store, Options { fuel: 8, ..JS })?;
    for calls in [
        &[NEXT][..],
        &[NEXT; 9],
        &[NEXT, NEXT],
        &[
            NEXT,
            BatchCall {
                arguments: b"{",
                ..SECOND
            },
        ],
    ] {
        assert_eq!(
            machine.checkpoint_batch(CheckpointBatch { calls, ..REQUEST }),
            Err(Error::Invalid)
        );
    }
    let oversized = vec![0; 20_481];
    let snapshot = vec![1; 20_480];
    assert_eq!(
        machine.checkpoint_batch(CheckpointBatch {
            snapshot: &oversized,
            ..REQUEST
        }),
        Err(Error::Invalid)
    );
    let calls = [1, 2, 3, 4, 5, 6, 7, 8].map(|call| BatchCall {
        call,
        arguments: &[b'1'; 256],
        ..NEXT
    });
    let request = CheckpointBatch {
        calls: &calls,
        snapshot: &snapshot,
        ..REQUEST
    };
    machine.checkpoint_batch(request)?;
    machine.accept_batch(request)?;
    for call in 1..=8 {
        machine.record_reply(RecordReply {
            call,
            reply: &[255; 512],
            ..LAST_REPLY
        })?;
    }
    assert_eq!(
        machine.advance_batch(AdvanceBatch {
            call: 1,
            snapshot: &oversized,
            ..ADVANCE
        }),
        Err(Error::Invalid)
    );
    machine.advance_batch(AdvanceBatch {
        call: 1,
        snapshot: &snapshot,
        ..ADVANCE
    })?;
    let saved = machine.get_batch("copy")?;
    assert_eq!(saved.snapshot, snapshot);
    assert_eq!(saved.replies.len(), 8);
    assert_eq!(saved.cursor, 1);
    Ok(())
}

#[test]
fn scripts_resume_after_one_step_with_only_their_own_grant() -> Result<(), Error> {
    for (script, denied, grants, stdout) in
        [(PYTHON, SH, 4, b"42\n".as_slice()), (SH, PYTHON, 8, b"hi")]
    {
        let store = MemoryStore::default();
        let options = Options {
            grants,
            ..Options::default()
        };
        let mut machine = Os::create_stored(
            &store,
            Options {
                grants: 15,
                ..options
            },
        )?;
        machine.scope(Scope {
            grants,
            fuel: options.fuel,
        })?;
        machine.scope(Scope {
            grants: 15,
            fuel: options.fuel,
        })?;
        assert_eq!(machine.spawn_script(denied), Err(Error::PermissionDenied));
        machine.spawn_script(script)?;
        machine.step()?;
        let checkpoint = machine.get_job(script.id)?;
        assert_eq!(checkpoint.status, Status::Running);
        assert_eq!(checkpoint.fuel, 1);
        let restricted = Options {
            grants: 15 ^ grants,
            ..options
        };
        assert_eq!(
            machine.scope(Scope {
                grants: restricted.grants,
                fuel: options.fuel
            }),
            Err(Error::PermissionDenied)
        );
        machine.suspend()?;
        assert_eq!(
            Os::restore_stored(&store, restricted, Claim::Released).err(),
            Some(Error::PermissionDenied)
        );
        let mut owner = Os::restore_stored(&store, options, Claim::Released)?;
        assert_eq!(owner.get_job(script.id)?, checkpoint);
        let receipt = owner.wait(script.id)?;
        assert_eq!(receipt.status, Status::Exited);
        assert_eq!(receipt.stdout, stdout);
        assert!(receipt.fuel > checkpoint.fuel);
        assert_eq!(owner.wait(script.id)?, receipt);
    }
    Ok(())
}

#[test]
fn rejected_scripts_leave_the_head_unchanged() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut machine = Os::create_stored(
        &store,
        Options {
            grants: 15,
            ..Options::default()
        },
    )?;
    let saved = store.load(machine.id())?;
    let mut source = b"import os".to_vec();
    source.resize(4096, b' ');
    assert_eq!(
        machine.spawn_script(SpawnScript {
            source: &source,
            ..PYTHON
        }),
        Err(Error::NotCheckpointable)
    );
    source.push(b' ');
    assert_eq!(
        machine.spawn_script(SpawnScript {
            source: &source,
            ..PYTHON
        }),
        Err(Error::Invalid)
    );
    assert_eq!(
        machine.spawn_script(SpawnScript { name: "cat", ..SH }),
        Err(Error::NotCheckpointable)
    );
    assert_eq!(store.load(machine.id())?, saved);
    Ok(())
}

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
        Os::restore_stored(&store, Options::default(), Claim::Released).err(),
        Some(Error::PermissionDenied)
    );

    let mut owner = Os::restore_stored(&store, options, Claim::Released)?;
    assert_eq!(owner.get_job("copy")?, checkpoint);
    assert_eq!(
        Os::restore_stored(&store, options, Claim::Released).err(),
        Some(Error::Busy)
    );
    let receipt = owner.wait("copy")?;
    assert_eq!(receipt.status, Status::Exited);
    assert_eq!(receipt.stdout, b"AB");
    assert!(receipt.fuel > checkpoint.fuel);
    assert_eq!(owner.wait("copy")?, receipt);
    assert_eq!(owner.spawn(COPY), Err(Error::Busy));
    let mut reader = Os::restore_stored(&store, options, Claim::Released)?;
    assert_eq!(owner.get_job("copy"), Err(Error::OwnershipLost));
    assert_eq!(reader.wait("copy")?, receipt);
    let mut next = Os::restore_stored(&store, options, Claim::Released)?;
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
        Os::restore_stored(&store, Options::default(), Claim::Takeover).err(),
        Some(Error::NotFound)
    );
    assert_eq!(stale.spawn(COPY), Err(Error::PermissionDenied));
    stale.spawn(Spawn {
        name: "cat",
        ..COPY
    })?;
    let mut owner = Os::restore_stored(&store, options, Claim::Takeover)?;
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

#[test]
fn scope_survives_wider_requests_and_restore() -> Result<(), Error> {
    let store = MemoryStore::default();
    let options = Options {
        id: "parent",
        grants: 3,
        fuel: 1_000_000,
    };
    let mut machine = Os::create_stored(&store, options)?;
    machine.scope(Scope { grants: 1, fuel: 2 })?;
    machine.scope(Scope {
        grants: 3,
        fuel: 100,
    })?;
    assert_eq!(machine.spawn(COPY), Err(Error::PermissionDenied));
    let mut child = machine.fork(Options {
        id: "child",
        ..options
    })?;
    assert_eq!(child.spawn(COPY), Err(Error::PermissionDenied));
    child.scope(Scope { grants: 2, fuel: 1 })?;
    let cat = Spawn {
        name: "cat",
        ..COPY
    };
    assert_eq!(child.spawn(cat), Err(Error::PermissionDenied));
    machine.spawn(cat)?;
    machine.step()?;
    machine.suspend()?;
    assert_eq!(
        Os::restore_stored(
            &store,
            Options {
                grants: 0,
                ..options
            },
            Claim::Released
        )
        .err(),
        Some(Error::PermissionDenied)
    );
    let mut resumed = Os::restore_stored(&store, options, Claim::Released)?;
    let receipt = resumed.wait("copy")?;
    assert_eq!(receipt.status, Status::Limited);
    assert_eq!(receipt.fuel, 2);
    Ok(())
}

#[test]
fn fork_keeps_the_checkpoint_and_leaves_the_source_untouched() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut source = Os::create_stored(
        &store,
        Options {
            grants: 3,
            ..Options::default()
        },
    )?;
    source.spawn(COPY)?;
    for _ in 0..5 {
        source.step()?;
    }
    let saved = store.load(source.id())?;
    let options = Options {
        id: "child",
        grants: 3,
        fuel: 5,
    };
    assert_eq!(
        source
            .fork(Options {
                id: "default",
                ..options
            })
            .err(),
        Some(Error::Invalid)
    );
    let mut child = source.fork(options)?;
    assert_eq!(child.id(), "child");
    assert_eq!(source.fork(options).err(), Some(Error::OwnershipLost));
    assert_eq!(
        child.wait("copy")?,
        Job {
            status: Status::Limited,
            fuel: 5,
            stdout: b"A".to_vec()
        }
    );
    assert_eq!(store.load(source.id())?, saved);
    assert_eq!(
        source.wait("copy")?,
        Job {
            status: Status::Exited,
            fuel: 12,
            stdout: b"AB".to_vec()
        }
    );
    Ok(())
}

#[test]
fn rejected_restrictions_do_not_publish() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut source = Os::create_stored(
        &store,
        Options {
            grants: 3,
            ..Options::default()
        },
    )?;
    source.spawn(COPY)?;
    for _ in 0..5 {
        source.step()?;
    }
    let saved = store.load(source.id())?;
    for (grants, fuel, error) in [
        (1, 5, Error::PermissionDenied),
        (3, 4, Error::Limited),
        (3, 0, Error::Invalid),
        (3, 1_000_001, Error::Invalid),
        (32, 5, Error::Invalid),
    ] {
        assert_eq!(
            source.scope(Scope { grants, fuel }).err().as_ref(),
            Some(&error)
        );
        assert_eq!(
            source
                .fork(Options {
                    id: "child",
                    grants,
                    fuel,
                })
                .err(),
            Some(error)
        );
    }
    assert_eq!(store.load("child")?, None);
    assert_eq!(store.load(source.id())?, saved);
    source.cancel()?;
    assert_eq!(
        source.scope(Scope {
            grants: 3,
            fuel: 100
        }),
        Err(Error::Busy)
    );
    assert_eq!(
        source
            .fork(Options {
                id: "late",
                fuel: 100,
                grants: 3,
            })
            .err(),
        Some(Error::Busy)
    );
    assert_eq!(store.load("late")?, None);
    Ok(())
}

#[test]
fn fork_fences_a_replaced_owner_even_with_identical_bytes() -> Result<(), Error> {
    let store = MemoryStore::default();
    let mut stale = Os::create_stored(&store, Options::default())?;
    let mut owner = Os::restore_stored(&store, Options::default(), Claim::Takeover)?;
    let options = Options {
        id: "child",
        ..Options::default()
    };
    assert_eq!(stale.fork(options).err(), Some(Error::OwnershipLost));
    assert_eq!(store.load("child")?, None);
    let mut child = owner.fork(options)?;
    let _next = Os::restore_stored(&store, options, Claim::Takeover)?;
    assert_eq!(
        child.scope(Scope { grants: 0, fuel: 1 }),
        Err(Error::OwnershipLost)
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
        Os::restore_stored(&store, options, Claim::Released).err(),
        Some(Error::Busy)
    );
    let mut owner = Os::restore_stored(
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
    for id in ["", "a\0", "a/b", &"x".repeat(65)] {
        assert_eq!(
            machine.fork(Options { id, ..options }).err(),
            Some(Error::Invalid)
        );
    }
    assert_eq!(machine.spawn(COPY), Err(Error::PermissionDenied));
    for name in ["js", "sh", "cat\0", "scope", "fork"] {
        assert_eq!(
            machine.spawn(Spawn { name, ..COPY }),
            Err(Error::NotCheckpointable)
        );
    }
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
        Os::restore_stored(&bad, options, Claim::Takeover).err(),
        Some(Error::Storage)
    );
    assert_eq!(bad.load(machine.id())?.ok_or(Error::NotFound)?.token, 1);
    Ok(())
}
