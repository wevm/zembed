//! A dedicated `GateStore` session carries workspace facts, not model turns.
//! `GateFactLog` ignores results without a model use (nanocode 3bd6e6f9, gates/src/facts.rs:760).

use super::{Claim, Locked, Outcome, unavailable, uncertain};
use nanocode_durability_core::{
    EffectResult, Fact, Intent, IntentTarget, StoreError, StoredFact, Value,
};
use nanocode_gatelog::{
    Codec, Content, Encoded, Entry, GateStore, Head, Header, InputClass, Kind, LiveSink,
    OpenedLive, Session, SnapshotSink, decode, encode,
};
use nanocode_sync::block_on;
use nanocode_workspace_fs::Digest;
use serde::{Deserialize, Serialize};
use serde_json::value::to_raw_value;
use std::io;
use zembed::os::mount::{Error, Reply, Request};

const TOOL: &str = "zembed.mount";

#[derive(Serialize, Deserialize)]
pub(super) struct Position {
    session: String,
    epoch: u64,
    last: u64,
}

impl Position {
    pub(super) fn provision(store: &dyn GateStore, identity: &[String; 4]) -> io::Result<Self> {
        let key = Digest::of(&serde_json::to_vec(identity)?).hex();
        let session = Session::new(format!("{TOOL}/{key}"));
        if block_on(store.tip(&session))
            .map_err(io::Error::other)?
            .is_some()
        {
            return Err(io::ErrorKind::AlreadyExists.into());
        }
        let head = block_on(store.claim(&session)).map_err(io::Error::other)?;
        if head.last != 0 || head.epoch == 0 {
            return Err(io::ErrorKind::InvalidData.into());
        }
        Ok(Self {
            session: session.id().into(),
            epoch: head.epoch,
            last: 0,
        })
    }

    pub(super) fn check(&self, store: &dyn GateStore, claim: &Claim) -> Result<(), Error> {
        let session = Session::new(&self.session);
        let tip = block_on(store.tip(&session))
            .map_err(unavailable)?
            .ok_or(Error::Binding)?;
        if tip.head.epoch != self.epoch {
            return Err(Error::Fenced);
        }
        let beyond = if claim.inflight.is_some() { 2 } else { 0 };
        if tip.head.root != 0 || !(self.last..=self.last + beyond).contains(&tip.head.last) {
            return Err(Error::Uncertain);
        }
        Ok(())
    }
}

fn intent(request: &Request, identity: &[String; 4]) -> Result<Vec<u8>, Error> {
    let body = to_raw_value(&(
        identity,
        &request.path,
        request.op as u32,
        request.expected_revision,
        &request.bytes,
    ))
    .map_err(unavailable)?;
    let fact = StoredFact::Intent(Intent {
        turn: None,
        call_id: request.id.clone(),
        tool: TOOL.into(),
        cell: false,
        target: IntentTarget::Nested {
            parent: TOOL.into(),
            input: Value::Inline(body),
        },
    });
    serde_json::to_vec(&fact).map_err(unavailable)
}

fn result(id: &str, outcome: &Outcome) -> Result<Vec<u8>, Error> {
    let fact = StoredFact::EffectResult(EffectResult {
        call_id: id.into(),
        tool: Some(TOOL.into()),
        duration_ns: None,
        status: None,
        structured_result: None,
        output: Value::Inline(to_raw_value(outcome).map_err(uncertain)?),
    });
    serde_json::to_vec(&fact).map_err(uncertain)
}

fn gate(session: &Session, head: Head, bytes: Vec<u8>, kind: Kind) -> Result<Encoded, Error> {
    let header = Header {
        kind,
        epoch: head.epoch,
        seq: head.next(),
        turn: head.last / 2 + 1,
    };
    let entry = Entry::Input {
        class: InputClass::Harness,
        id: u128::from(header.seq).to_le_bytes(),
        content: Content::Inline(bytes),
    };
    encode(session.key(), header, &[entry], Vec::new(), Codec::Plain).map_err(uncertain)
}

struct History<'a> {
    session: &'a Session,
    id: &'a str,
    intent: &'a [u8],
    seen: u64,
    pending: Option<String>,
    confirmed: Option<String>,
    answer: Option<Result<Outcome, Error>>,
}

impl LiveSink for History<'_> {
    fn head(&mut self, head: Head) -> Result<(), StoreError> {
        if head.root != 0 || head.deferred_base != 0 {
            return Err(StoreError::Fenced);
        }
        Ok(())
    }

    fn gate(&mut self, seq: u64, record: &[u8]) -> Result<(), StoreError> {
        let decoded =
            decode(self.session.key(), record).map_err(|e| StoreError::Backend(e.to_string()))?;
        if seq != self.seen + 1 || decoded.header.seq != seq {
            return Err(StoreError::Fenced);
        }
        self.seen = seq;
        let [
            Entry::Input {
                class: InputClass::Harness,
                content: Content::Inline(raw),
                ..
            },
        ] = decoded.entries.as_slice()
        else {
            return Err(StoreError::Fenced);
        };
        let fact: StoredFact =
            serde_json::from_slice(raw).map_err(|e| StoreError::Backend(e.to_string()))?;
        match fact {
            Fact::Intent(call)
                if self.pending.is_none()
                    && call.tool == TOOL
                    && decoded.header.kind == Kind::Effect =>
            {
                if call.call_id == self.id {
                    self.answer = Some(Err(if raw == self.intent {
                        Error::Uncertain
                    } else {
                        Error::Conflict
                    }));
                }
                self.pending = Some(call.call_id);
            }
            Fact::EffectResult(reply)
                if self.pending.as_ref() == Some(&reply.call_id)
                    && reply.tool.as_deref() == Some(TOOL)
                    && decoded.header.kind == Kind::Reply =>
            {
                self.pending = None;
                if reply.call_id == self.id && !matches!(self.answer, Some(Err(Error::Conflict))) {
                    let Value::Inline(body) = reply.output else {
                        return Err(StoreError::Fenced);
                    };
                    let outcome = serde_json::from_str(body.get())
                        .map_err(|e| StoreError::Backend(e.to_string()))?;
                    self.answer = match outcome {
                        Outcome::Failed(Error::Limit) => None,
                        other => Some(Ok(other)),
                    };
                }
                self.confirmed = Some(reply.call_id);
            }
            _ => return Err(StoreError::Fenced),
        }
        Ok(())
    }
}

struct NoSnapshot;

impl SnapshotSink for NoSnapshot {
    fn row(&mut self, _: &[u8], _: &[u8]) -> Result<(), StoreError> {
        Err(StoreError::Fenced)
    }
}

impl Locked<'_> {
    // The directory lock serializes local claims. A gate owner can also change during a blob wait.
    pub(crate) fn before_commit(&self) -> Result<(), Error> {
        if let Some(store) = self.store {
            let position = self.claim.gates.as_ref().ok_or(Error::Binding)?;
            let session = Session::new(&position.session);
            let tip = block_on(store.tip(&session))
                .map_err(uncertain)?
                .ok_or(Error::Binding)?;
            if tip.head.epoch != position.epoch {
                return Err(Error::Fenced);
            }
            if tip.head.root != 0 || tip.head.last != position.last + 1 {
                return Err(Error::Uncertain);
            }
        }
        Ok(())
    }

    fn reserve(&mut self, id: &str, intent_bytes: u64, limit: u32) -> Result<u64, Error> {
        // Reserve a full JSON byte array, envelope, escaped ID and wire header before admission.
        let reserve = 4 * u64::from(limit) + 6 * id.len() as u64 + 1024;
        self.claim.remaining = self
            .claim
            .remaining
            .checked_sub(intent_bytes + reserve)
            .ok_or(Error::Limit)?;
        self.claim.inflight = Some(Digest::of(id.as_bytes()).hex());
        self.persist()?;
        Ok(reserve)
    }

    pub(super) fn run_gated(
        mut self,
        store: &dyn GateStore,
        request: &Request,
        limit: u32,
        dispatch: impl FnOnce(&Self) -> Result<Reply, Error>,
    ) -> Result<Reply, Error> {
        let position = self.claim.gates.as_mut().ok_or(Error::Binding)?;
        let session = Session::new(&position.session);
        let body = intent(request, &self.claim.identity)?;
        let mut history = History {
            session: &session,
            id: &request.id,
            intent: &body,
            seen: 0,
            pending: None,
            confirmed: None,
            answer: None,
        };
        // Nanocode 3bd6e6f9 gatelog/src/sqlite.rs restores a sole writer's slot on open_live.
        let OpenedLive::Live(head, _) =
            block_on(store.open_live(&session, &mut NoSnapshot, &mut history))
                .map_err(uncertain)?
        else {
            return Err(Error::Uncertain);
        };
        let beyond = if self.claim.inflight.is_some() { 2 } else { 0 };
        if head.epoch != position.epoch
            || history.seen != head.last
            || !(position.last..=position.last + beyond).contains(&head.last)
        {
            return Err(Error::Uncertain);
        }
        // A lost result acknowledgement leaves the full reservation charged even after recovery.
        if head.last == position.last + 2 && history.pending.is_none() {
            let id = history.confirmed.ok_or(Error::Uncertain)?;
            if self.claim.inflight != Some(Digest::of(id.as_bytes()).hex()) {
                return Err(Error::Uncertain);
            }
            position.last = head.last;
            self.claim.inflight = None;
            self.persist().map_err(uncertain)?;
        }
        if let Some(answer) = history.answer {
            return answer?.deliver(limit);
        }
        if history.pending.is_some() || self.claim.inflight.is_some() {
            return Err(Error::Uncertain);
        }
        let first = gate(&session, head, body, Kind::Effect)?;
        let reserve = self.reserve(&request.id, first.bytes.len() as u64, limit)?;
        let next = block_on(store.append(&session, head, &first)).map_err(uncertain)?;
        if next != head.after(Kind::Effect, head.next()) {
            return Err(Error::Uncertain);
        }
        let outcome = match dispatch(&self) {
            Ok(Reply { bytes, revision }) => Outcome::Reply { bytes, revision },
            Err(Error::Fenced) => return Err(Error::Fenced),
            Err(Error::Uncertain) => return Err(Error::Uncertain),
            Err(e) => Outcome::Failed(e),
        };
        let last = gate(&session, next, result(&request.id, &outcome)?, Kind::Reply)?;
        let refund = reserve
            .checked_sub(last.bytes.len() as u64)
            .ok_or(Error::Uncertain)?;
        let end = block_on(store.append(&session, next, &last)).map_err(uncertain)?;
        if end != next.after(Kind::Reply, next.next()) {
            return Err(Error::Uncertain);
        }
        self.claim.gates.as_mut().ok_or(Error::Binding)?.last = end.last;
        self.claim.remaining += refund;
        self.claim.inflight = None;
        self.persist().map_err(uncertain)?;
        outcome.deliver(limit)
    }
}
