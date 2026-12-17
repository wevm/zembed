//! Drive live mounts through the Rust API: claims, fencing, saved replies and the view's grants.
#[path = "../../support.test.rs"]
mod support;

use std::sync::{Arc, Mutex, PoisonError};
use support::{Block, wait};
use zembed::sandbox::files::live::{
    self, Action, Answer, Binding, Grants, Observation, Op, Record, Refusal, Request,
};
use zembed::sandbox::{self, HostError};
use zembed::{Sandbox, backends};

fn binding() -> Binding {
    Binding {
        tenant: "team".into(),
        provider: "local".into(),
        workspace: "project".into(),
        incarnation: "one".into(),
    }
}

#[derive(Default)]
struct State {
    actual: Binding,
    epoch: u32,
    file: live::Reply,
    entries: Vec<(Request, live::Reply)>,
    calls: Vec<String>,
}

/// One serialized worker over one file, which applies the core's decision to each effect.
#[derive(Clone)]
struct Journal {
    state: Arc<Mutex<State>>,
    later: bool,
}

impl Journal {
    fn new(later: bool) -> Self {
        let state = State {
            actual: binding(),
            file: live::Reply {
                bytes: b"A".to_vec(),
                revision: 1,
            },
            ..State::default()
        };
        Self {
            state: Arc::new(Mutex::new(state)),
            later,
        }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn answer<T: Send + 'static>(&self, result: Result<T, Refusal>) -> Answer<T> {
        if self.later {
            return Answer::Later(Box::pin(async move { result }));
        }
        Answer::Now(result)
    }

    fn effect(&self, epoch: u32, request: &Request) -> Result<live::Reply, Refusal> {
        let mut state = self.lock();
        state
            .calls
            .push(format!("{:?} {} {}", request.op, request.id, request.path));
        let prior = state
            .entries
            .iter()
            .find(|(saved, _)| saved.id == request.id);
        let exact =
            prior.is_some_and(|(saved, _)| saved.op == request.op && saved.bytes == request.bytes);
        let action = live::decide(Observation {
            binding: true,
            epoch: epoch == state.epoch,
            exact,
            record: if prior.is_some() {
                Record::Saved
            } else {
                Record::Vacant
            },
            revision: request.expected_revision.unwrap_or(state.file.revision)
                == state.file.revision,
            append: request.op == Op::Append,
        });
        match action {
            Action::Replay => {
                return Ok(prior.map(|(_, reply)| reply.clone()).unwrap_or_default());
            }
            Action::Fenced => return Err(Refusal::Fenced),
            Action::Commit => {}
            _ => return Err(Refusal::Conflict),
        }
        let mut bytes = if request.op == Op::Replace {
            Vec::new()
        } else {
            state.file.bytes.clone()
        };
        bytes.extend_from_slice(&request.bytes);
        let revision = state.file.revision + u32::from(request.op != Op::Read);
        state.file = live::Reply { bytes, revision };
        let saved = state.file.clone();
        state.entries.push((request.clone(), saved.clone()));
        Ok(saved)
    }
}

impl live::Worker for Journal {
    fn binding(&self) -> Answer<Binding> {
        let actual = self.lock().actual.clone();
        self.answer(Ok(actual))
    }

    fn claim(&self, expected: Option<&Binding>, grants: Grants) -> Answer<u32> {
        let mut state = self.lock();
        state.calls.push(format!(
            "claim {} {} {}",
            grants.read, grants.write, grants.max_bytes
        ));
        let result = if expected == Some(&state.actual) {
            state.epoch += 1;
            Ok(state.epoch)
        } else {
            Err(Refusal::Denied)
        };
        drop(state);
        self.answer(result)
    }

    fn execute(&self, epoch: u32, request: &Request) -> Answer<live::Reply> {
        let result = self.effect(epoch, request);
        self.answer(result)
    }
}

fn create(journal: &Journal, max_bytes: u32) -> Result<Sandbox, HostError> {
    Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::FsOptions {
                mounts: vec![(
                    "/w".into(),
                    Arc::new(backends::live(max_bytes, journal.clone()).binding(binding())),
                )],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })
}

fn append(id: &str, bytes: &[u8]) -> Request {
    Request {
        id: id.into(),
        path: "/w/log".into(),
        op: Op::Append,
        bytes: bytes.to_vec(),
        expected_revision: None,
    }
}

fn read() -> Request {
    Request {
        id: "read".into(),
        path: "/w/log".into(),
        op: Op::Read,
        bytes: Vec::new(),
        expected_revision: None,
    }
}

#[test]
fn fences_older_claims_and_replays_saved_replies() -> Result<(), HostError> {
    let journal = Journal::new(false);
    let owner = create(&journal, 16)?;
    assert_eq!(journal.lock().epoch, 0);
    let first = owner.fs.claim("/w").block()?;
    assert_eq!(first.execute(&append("b", b"B")).block()?.bytes, b"AB");
    let stale = Request {
        id: "stale".into(),
        op: Op::Replace,
        expected_revision: Some(1),
        ..append("stale", b"X")
    };
    assert_eq!(first.execute(&stale).block(), Err(HostError::Conflict));
    let second = owner.fs.claim("/w").block()?;
    assert_eq!(
        first.execute(&append("b", b"B")).block(),
        Err(HostError::Fenced)
    );
    second.execute(&append("c", b"C")).block()?;
    let replies = second.bulk(&[append("b", b"B"), read()]).block()?;
    assert_eq!(
        replies,
        [
            live::Reply {
                bytes: b"AB".to_vec(),
                revision: 2
            },
            live::Reply {
                bytes: b"ABC".to_vec(),
                revision: 3
            },
        ]
    );
    assert_eq!(
        second.execute(&append("b", b"D")).block(),
        Err(HostError::Conflict)
    );
    // A worker that reports another binding never delivers its reply.
    journal.lock().actual.workspace = "other".into();
    assert_eq!(second.execute(&read()).block(), Err(HostError::Denied));
    assert!(matches!(
        owner.fs.claim("/w").block(),
        Err(HostError::Denied)
    ));
    journal.lock().actual = binding();
    assert_eq!(
        journal.lock().calls,
        [
            "claim true true 16",
            "Append b /log",
            "Replace stale /log",
            "claim true true 16",
            "Append b /log",
            "Append c /log",
            "Append b /log",
            "Read read /log",
            "Append b /log",
        ]
    );
    owner.close();
    assert_eq!(second.execute(&read()).block(), Err(HostError::Closed));
    Ok(())
}

#[test]
fn bounds_a_claim_by_the_view_the_path_and_the_cap() -> Result<(), HostError> {
    let journal = Journal::new(false);
    let owner = create(&journal, 4)?;
    let reader = owner.scope(sandbox::Scope {
        permissions: Some(sandbox::files::Permissions {
            read: Some(vec!["/w".into()]),
            write: Some(Vec::new()),
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let session = reader.fs.claim("/w").block()?;
    assert_eq!(
        session.execute(&append("b", b"B")).block(),
        Err(HostError::Denied)
    );
    let dotted = Request {
        path: "/w/../log".into(),
        ..read()
    };
    assert_eq!(session.execute(&dotted).block(), Err(HostError::Invalid));
    let outside = Request {
        path: "/work/log".into(),
        ..read()
    };
    assert_eq!(session.execute(&outside).block(), Err(HostError::Denied));
    let writer = owner.fs.claim("/w").block()?;
    assert_eq!(
        writer.execute(&append("b", b"12345")).block(),
        Err(HostError::Limit)
    );
    assert!(matches!(
        owner.fs.claim("/work").block(),
        Err(HostError::NotFound)
    ));
    let none = owner.scope(sandbox::Scope::default().tools(Vec::new()))?;
    assert!(matches!(
        none.fs.claim("/w").block(),
        Err(HostError::Denied)
    ));
    // A rename into the mount fails before either side changes, as across any two mounts.
    owner
        .fs
        .write_file(b"/work/a", b"A", sandbox::files::Mode::Upsert)
        .block()?;
    assert_eq!(
        owner.fs.rename(b"/work/a", b"/w/a").block(),
        Err(HostError::CrossDevice)
    );
    assert_eq!(
        journal.lock().calls,
        ["claim true false 4", "claim true true 4"]
    );
    Ok(())
}

#[test]
fn awaits_a_worker_that_answers_later_and_runs_each_effect_once() -> Result<(), HostError> {
    let journal = Journal::new(true);
    let owner = create(&journal, 16)?;
    let session = wait(owner.fs.claim("/w"))?;
    let replies = session
        .bulk(&[append("b", b"B"), append("b", b"B")])
        .block()?;
    assert_eq!(replies.first(), replies.get(1));
    assert_eq!(
        replies.first().map(|reply| reply.bytes.clone()),
        Some(b"AB".to_vec())
    );
    assert_eq!(
        session.execute(&append("b", b"X")).block(),
        Err(HostError::Conflict)
    );
    assert_eq!(
        journal.lock().calls,
        [
            "claim true true 16",
            "Append b /log",
            "Append b /log",
            "Append b /log"
        ]
    );
    Ok(())
}

/// A worker with only `execute`, which records each epoch it receives.
#[derive(Clone, Default)]
struct Plain(Arc<Mutex<Vec<u32>>>);

impl live::Worker for Plain {
    fn execute(&self, epoch: u32, _: &Request) -> Answer<live::Reply> {
        self.0
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push(epoch);
        Answer::Now(Ok(live::Reply {
            bytes: b"A".to_vec(),
            revision: 1,
        }))
    }
}

#[test]
fn issues_epochs_and_fences_in_the_core_for_a_worker_with_only_execute() -> Result<(), HostError> {
    let worker = Plain::default();
    let owner = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::FsOptions {
                mounts: vec![("/w".into(), Arc::new(backends::live(16, worker.clone())))],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let old = owner.fs.claim("/w").block()?;
    let current = owner.fs.claim("/w").block()?;
    assert_eq!(old.execute(&read()).block(), Err(HostError::Fenced));
    current.execute(&read()).block()?;
    owner.fs.claim("/w").block()?.execute(&read()).block()?;
    assert_eq!(
        *worker.0.lock().unwrap_or_else(PoisonError::into_inner),
        [2, 3]
    );
    // A bound mount skips the identity check of a worker without `binding`.
    let live = backends::live(16, worker.clone()).binding(binding());
    let bound = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::FsOptions {
                mounts: vec![("/w".into(), Arc::new(live))],
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    bound.fs.claim("/w").block()?.execute(&read()).block()?;
    Ok(())
}

#[test]
fn decides_each_journal_entry_in_the_core() {
    let fresh = Observation {
        binding: true,
        epoch: true,
        exact: false,
        record: Record::Vacant,
        revision: true,
        append: false,
    };
    assert_eq!(live::decide(fresh), Action::Commit);
    assert_eq!(
        live::decide(Observation {
            revision: false,
            append: true,
            ..fresh
        }),
        Action::Retry
    );
    assert_eq!(
        live::decide(Observation {
            revision: false,
            ..fresh
        }),
        Action::Conflict
    );
    let intent = Observation {
        exact: true,
        record: Record::Intent,
        ..fresh
    };
    assert_eq!(live::decide(intent), Action::Uncertain);
    let saved = Observation {
        exact: true,
        record: Record::Saved,
        ..fresh
    };
    assert_eq!(live::decide(saved), Action::Replay);
    assert_eq!(
        live::decide(Observation {
            epoch: false,
            ..saved
        }),
        Action::Fenced
    );
    assert_eq!(
        live::decide(Observation {
            binding: false,
            ..saved
        }),
        Action::RejectBinding
    );
}
