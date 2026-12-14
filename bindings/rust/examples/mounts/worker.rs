//! A single workspace for the life of this process. A durable worker persists the same state.
use std::{collections::BTreeMap, sync::Mutex};
use zembed::os::mount::{Binding, Error, Grants, Op, Reply, Request, Worker};

#[derive(Default)]
pub(crate) struct Workspace(pub Mutex<State>);

#[derive(Default)]
pub(crate) struct State {
    pub epoch: u32,
    pub calls: u32,
    pub lose_write: bool,
    pub race: bool,
    grants: Option<Grants>,
    pub files: BTreeMap<String, Reply>,
    pub journal: BTreeMap<String, (Request, Result<Reply, Error>)>,
}

impl Worker for Workspace {
    fn binding(&self) -> Binding {
        Binding {
            tenant: "team".into(),
            provider: "memory".into(),
            workspace: "project".into(),
            incarnation: "first".into(),
        }
    }

    fn claim(&self, expected: &Binding, grants: Grants) -> Result<u32, Error> {
        if *expected != self.binding() {
            return Err(Error::Binding);
        }
        if !grants.read || !(1..=16 << 20).contains(&grants.max_bytes) {
            return Err(Error::Denied);
        }
        let mut state = self.0.lock().map_err(|_| Error::Unavailable)?;
        state.epoch = state.epoch.checked_add(1).ok_or(Error::Limit)?;
        state.grants = Some(grants);
        Ok(state.epoch)
    }

    fn supports_create(&self) -> bool {
        true
    }

    fn execute(&self, epoch: u32, request: &Request) -> Result<Reply, Error> {
        let mut state = self.0.lock().map_err(|_| Error::Unavailable)?;
        state.calls += 1;
        let result = Self::publish(&mut state, epoch, request);
        // Interleave peer edits after publication, before the shell receives the reply.
        if state.race && result == Err(Error::NotFound) && request.op == Op::Read {
            state.files.insert(
                request.path.clone(),
                Reply {
                    bytes: vec![b'B'],
                    revision: 1,
                },
            );
        }
        let reply = result?;
        if state.race && request.op == Op::Replace && reply.bytes.is_empty() {
            let file = state.files.get_mut(&request.path).ok_or(Error::NotFound)?;
            file.revision = file.revision.checked_add(1).ok_or(Error::Limit)?;
            file.bytes.push(b'B');
        }
        if state.lose_write && !request.bytes.is_empty() {
            return Err(Error::Unavailable);
        }
        Ok(reply)
    }
}

impl Workspace {
    fn publish(state: &mut State, epoch: u32, request: &Request) -> Result<Reply, Error> {
        if epoch != state.epoch {
            return Err(Error::Fenced);
        }
        let grants = state.grants.ok_or(Error::Denied)?;
        grants.check(request)?;
        let limit = grants.max_bytes as usize;
        if let Some((original, receipt)) = state.journal.get(&request.id) {
            if original != request {
                return Err(Error::Conflict);
            }
            let reply = receipt.as_ref().map_err(|error| *error)?;
            if reply.bytes.len() > limit {
                return Err(Error::Limit);
            }
            return Ok(reply.clone());
        }
        if request.op != Op::Read
            && state.journal.values().any(|(pending, reply)| {
                matches!(reply, Err(Error::Uncertain))
                    && pending.op != Op::Read
                    && pending.path == request.path
            })
        {
            return Err(Error::Uncertain);
        }
        let current = state.files.get(&request.path);
        let reply = match request.op {
            Op::Read => {
                let Some(file) = current else {
                    state
                        .journal
                        .insert(request.id.clone(), (request.clone(), Err(Error::NotFound)));
                    return Err(Error::NotFound);
                };
                file.clone()
            }
            Op::Create if current.is_some() => {
                state
                    .journal
                    .insert(request.id.clone(), (request.clone(), Err(Error::Conflict)));
                return Err(Error::Conflict);
            }
            Op::Append | Op::Create | Op::Replace => {
                let revision = current.map_or(0, |file| file.revision);
                if request.op == Op::Replace && request.expected_revision != Some(revision) {
                    return Err(Error::Conflict);
                }
                let mut bytes = match (request.op, current) {
                    (Op::Append, Some(file)) => file.bytes.clone(),
                    _ => Vec::new(),
                };
                if request.bytes.len() > limit.saturating_sub(bytes.len()) {
                    return Err(Error::Limit);
                }
                bytes.extend_from_slice(&request.bytes);
                Reply {
                    bytes,
                    revision: revision.checked_add(1).ok_or(Error::Limit)?,
                }
            }
        };
        if reply.bytes.len() > limit {
            return Err(Error::Limit);
        }
        // This lock publishes files and receipts together. No caller can observe a partial commit.
        if request.op != Op::Read {
            state.files.insert(request.path.clone(), reply.clone());
        }
        state
            .journal
            .insert(request.id.clone(), (request.clone(), Ok(reply.clone())));
        Ok(reply)
    }
}
