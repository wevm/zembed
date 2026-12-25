//! A live mount: one outside worker owns the files below a mount point, their revisions and
//! the effect journal. A claim fences every older session with a new epoch, and each effect
//! carries a caller-stable ID, so a retry after a lost reply returns the saved reply.

use super::HostError;
use crate::native::LiveHandle;
use std::{future::Future, pin::Pin, sync::Arc};

/// A workspace's authenticated identity. A new revision alone never changes it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Binding {
    /// The tenant's identity.
    pub tenant: String,
    /// The provider's identity.
    pub provider: String,
    /// The workspace's identity within the tenant.
    pub workspace: String,
    /// The workspace's lifetime.
    pub incarnation: String,
}

/// The authority a claim asks for: the view's rights on the mount point and the byte cap.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Grants {
    /// Whether the view reads the mount.
    pub read: bool,
    /// Whether the view writes the mount.
    pub write: bool,
    /// The largest request body and reply, in bytes.
    pub max_bytes: u32,
}

/// What an effect does to one file. All three reply with the file after the effect.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Op {
    /// Read the file.
    Read,
    /// Append a suffix.
    Append,
    /// Replace the file at the expected revision.
    Replace,
}

/// One effect. Reuse an ID only for the exact same request on the original binding.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    /// Stable across process restarts.
    pub id: String,
    /// Absolute and below the mount point. The worker receives it below the mount point.
    pub path: String,
    /// What the effect does.
    pub op: Op,
    /// The bytes to append or to replace with. Empty for a read.
    pub bytes: Vec<u8>,
    /// The positive revision a replacement expects. Reads and appends take none.
    pub expected_revision: Option<u32>,
}

/// The file after the effect, at the effect's original position.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reply {
    /// The file's bytes.
    pub bytes: Vec<u8>,
    /// The file's positive revision.
    pub revision: u32,
}

/// The journal entry under an effect's ID, as the worker reads it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Record {
    /// No entry.
    Vacant,
    /// An intent without a saved result.
    Intent,
    /// A saved result.
    Saved,
}

/// What a worker does with one request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Action {
    /// Refuse: the transaction's binding differs.
    RejectBinding,
    /// Refuse: a newer claim fenced the epoch.
    Fenced,
    /// Refuse: the ID names another request, or a replacement's revision is stale.
    Conflict,
    /// Refuse: an intent has no saved result.
    Uncertain,
    /// Return the saved result.
    Replay,
    /// Look up the revision again and retry the append.
    Retry,
    /// Commit at the current revision.
    Commit,
}

/// One observation of a worker's journal and file.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[expect(
    clippy::struct_excessive_bools,
    reason = "Each flag is one bit of the core's decision table."
)]
pub struct Observation {
    /// Whether the transaction's binding matches.
    pub binding: bool,
    /// Whether the request's epoch is the current one.
    pub epoch: bool,
    /// Whether the request matches the journal entry in full.
    pub exact: bool,
    /// The journal entry under the request's ID.
    pub record: Record,
    /// Whether the expected or observed revision is current.
    pub revision: bool,
    /// Whether the request appends.
    pub append: bool,
}

/// The decision a worker applies within its transaction, as the runtime core computes it.
#[must_use]
pub fn decide(observation: Observation) -> Action {
    use crate::abi::{live_action, live_record};
    let flags = u32::from(observation.binding)
        | u32::from(observation.epoch) << 1
        | u32::from(observation.exact) << 2
        | u32::from(observation.revision) << 3
        | u32::from(observation.append) << 4;
    let record = match observation.record {
        Record::Vacant => live_record::VACANT,
        Record::Intent => live_record::INTENT,
        Record::Saved => live_record::SAVED,
    };
    match crate::native::live_decide(flags, record) {
        live_action::REJECT_BINDING => Action::RejectBinding,
        live_action::FENCED => Action::Fenced,
        live_action::CONFLICT => Action::Conflict,
        live_action::UNCERTAIN => Action::Uncertain,
        live_action::REPLAY => Action::Replay,
        live_action::RETRY => Action::Retry,
        _ => Action::Commit,
    }
}

/// A worker's refusal, which the caller receives as the matching [`HostError`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refusal {
    /// The binding or grants do not allow the request.
    Denied,
    /// The file does not exist.
    NotFound,
    /// The ID names another request, or a replacement's revision is stale.
    Conflict,
    /// A newer claim fenced the epoch.
    Fenced,
    /// An intent has no saved result.
    Uncertain,
    /// A size passes the worker's bound.
    Limit,
    /// The worker cannot answer now.
    Unavailable,
    /// The request is malformed.
    Invalid,
    /// The worker lacks the operation.
    Unsupported,
}

/// A future that answers one worker call.
pub type Later<T> = Pin<Box<dyn Future<Output = Result<T, Refusal>> + Send>>;

/// How a worker answers a call: at once, or later through a future the runtime polls.
pub enum Answer<T> {
    /// The answer, at once.
    Now(Result<T, Refusal>),
    /// The answer, once the future completes.
    Later(Later<T>),
}

/// The host's adapter to a live mount's authoritative journal. Only `execute` is required.
pub trait Worker: Send + Sync {
    /// The identity on the current connection. The default answers
    /// [`Refusal::Unsupported`], and the core then skips the identity check.
    fn binding(&self) -> Answer<Binding> {
        Answer::Now(Err(Refusal::Unsupported))
    }
    /// Verify the binding and grants, fence every older epoch and return a positive epoch. The
    /// default answers [`Refusal::Unsupported`], and the core then issues epochs and fences
    /// older sessions of this runtime itself. `expected` is `None` for a mount without a
    /// binding.
    fn claim(&self, _expected: Option<&Binding>, _grants: Grants) -> Answer<u32> {
        Answer::Now(Err(Refusal::Unsupported))
    }
    /// Check the epoch, binding and grants within the effect's transaction.
    fn execute(&self, epoch: u32, request: &Request) -> Answer<Reply>;
}

/// A live mount for `fs`, as [`crate::backends::live`] builds it. Guest calls never reach it,
/// and only [`super::Files::claim`] reaches its worker.
#[derive(Clone)]
pub struct Live {
    pub(crate) binding: Option<Binding>,
    pub(crate) max_bytes: u32,
    pub(crate) worker: Arc<dyn Worker>,
}

impl Live {
    /// Adds the identity the worker must report, which the core compares before and after
    /// every call. Without it, the core skips the identity check. Create refuses an empty part
    /// with [`HostError::Unsupported`].
    #[must_use]
    pub fn binding(mut self, binding: Binding) -> Self {
        self.binding = Some(binding);
        self
    }
}

impl super::backend::Backend for Live {
    fn live(&self) -> Option<&Live> {
        Some(self)
    }
}

/// One claim of a live mount. A later claim fences it, and closing its view ends it. Dropping
/// it releases the claim.
pub struct Session {
    pub(crate) handle: LiveHandle,
}

impl Session {
    /// Run one effect, or return the saved reply of an effect the worker already ran.
    ///
    /// # Errors
    /// Fails with the worker's refusal, such as [`HostError::Fenced`] or
    /// [`HostError::Conflict`], or with the view's, such as [`HostError::Denied`].
    pub async fn execute(&self, request: &Request) -> Result<Reply, HostError> {
        let mut replies = self.bulk(std::slice::from_ref(request)).await?;
        replies.pop().ok_or(HostError::Invalid)
    }

    /// Run each effect in order and stop at the first failure. After an interruption, run
    /// the same list with the same IDs: the saved prefix replays.
    ///
    /// # Errors
    /// Fails as [`Session::execute`] does, at the first failing effect.
    pub async fn bulk(&self, requests: &[Request]) -> Result<Vec<Reply>, HostError> {
        // Each request is five little-endian u32s, then its ID, path and bytes.
        let mut data = Vec::new();
        for request in requests {
            let op = match request.op {
                Op::Read => 0_u32,
                Op::Append => 1,
                Op::Replace => 2,
            };
            let lengths = [request.id.len(), request.path.len(), request.bytes.len()];
            let mut words = vec![op, request.expected_revision.unwrap_or(0)];
            for length in lengths {
                words.push(u32::try_from(length).map_err(|_| HostError::Limit)?);
            }
            for word in words {
                data.extend_from_slice(&word.to_le_bytes());
            }
            data.extend_from_slice(request.id.as_bytes());
            data.extend_from_slice(request.path.as_bytes());
            data.extend_from_slice(&request.bytes);
        }
        let out = self.handle.execute(&data).await?;
        // Each reply is its revision and its length as little-endian u32s, then its bytes.
        let mut replies = Vec::new();
        let mut rest = out.as_slice();
        while let (Some(revision), Some(length)) = (word(rest, 0), word(rest, 4)) {
            let end = 8 + usize::try_from(length).map_err(|_| HostError::Invalid)?;
            let bytes = rest.get(8..end).ok_or(HostError::Invalid)?.to_vec();
            replies.push(Reply { bytes, revision });
            rest = rest.get(end..).unwrap_or_default();
        }
        Ok(replies)
    }
}

fn word(bytes: &[u8], at: usize) -> Option<u32> {
    let four: [u8; 4] = bytes.get(at..at + 4)?.try_into().ok()?;
    Some(u32::from_le_bytes(four))
}
