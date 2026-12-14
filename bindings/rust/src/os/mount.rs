//! A live /w workspace. Only its worker owns files, epochs and durable receipts.
use super::{HostError, Shared, View, native};
use std::{fmt, sync::Arc};

/// Identity that must survive handoff unchanged.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Binding {
    /// Authenticated tenant.
    pub tenant: String,
    /// Stable provider name.
    pub provider: String,
    /// Workspace within this tenant and provider.
    pub workspace: String,
    /// Distinguish a new workspace that reuses a name.
    pub incarnation: String,
}

/// An immutable ceiling for one view.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[expect(clippy::struct_excessive_bools, reason = "Each right is independent.")]
pub struct Grants {
    /// Permit reads and receipt delivery.
    pub read: bool,
    /// Permit mutations with read access.
    pub write: bool,
    /// Permit removal with read and write access.
    pub remove: bool,
    /// Permit directory listings with read access.
    pub list: bool,
    /// Bound each input and result separately, from one byte through 16 MiB.
    pub max_bytes: u32,
}

impl Grants {
    /// Start with no authority.
    pub const fn new(max_bytes: u32) -> Self {
        Self {
            read: false,
            write: false,
            remove: false,
            list: false,
            max_bytes,
        }
    }

    pub(crate) fn rights(self) -> u8 {
        u8::from(self.read)
            | (u8::from(self.write) << 1)
            | (u8::from(self.remove) << 2)
            | (u8::from(self.list) << 3)
    }

    /// Check an effect against this ceiling before worker lookup or dispatch.
    ///
    /// # Errors
    /// Reject invalid paths, operations, revisions, ids, sizes and missing permissions.
    pub fn check(self, request: &Request) -> Result<(), Error> {
        if request.id.is_empty() || request.expected_revision == Some(0) {
            return Err(Error::Invalid);
        }
        if request.bytes.len() > self.max_bytes as usize {
            return Err(Error::Limit);
        }
        native::mount_check(
            &request.path,
            request.op,
            &request.bytes,
            request.expected_revision,
            self,
        )
    }
}

/// Operation codes match the shared Zig guard.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
#[repr(u32)]
pub enum Op {
    /// Observe a file and its revision.
    Read = 0,
    /// Add a suffix to the current file.
    Append = 1,
    /// Commit only at the caller's observed revision.
    Replace = 2,
    /// Create a file only if the path is absent.
    Create = 3,
    /// Delete only at the caller's observed revision.
    Remove = 4,
    /// List visible direct children of a directory.
    List = 5,
}

/// One immutable effect. Resume with all fields unchanged.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Request {
    /// Stable per-file effect identifier within the binding. The shell reserves `sh:`.
    pub id: String,
    /// Canonical absolute path below /w, or /w itself for a listing.
    pub path: String,
    /// Operation to perform.
    pub op: Op,
    /// Suffix for append, whole file for create or replace, empty otherwise.
    pub bytes: Vec<u8>,
    /// Nonzero revision for replacement or removal, absent otherwise.
    pub expected_revision: Option<u32>,
}

/// Original file bytes and revision at the effect, not at replay time.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reply {
    /// Whole file, empty for removal, or sorted unique visible UTF-8 names with trailing LFs.
    pub bytes: Vec<u8>,
    /// Worker revision, never zero.
    pub revision: u32,
}

/// Admission, dispatch and recovery failures.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Error {
    /// The worker rejected its binding inside the transaction.
    Binding,
    /// Owner closed this view.
    Closed,
    /// Missing permission or a different workspace at admission or delivery.
    Denied,
    /// Invalid request or worker response.
    Invalid,
    /// Input or receipt exceeds its ceiling.
    Limit,
    /// Unsupported operation.
    Unsupported,
    /// Existing create target, stale revision or reuse of an effect id with different input.
    Conflict,
    /// Another claim superseded this epoch.
    Fenced,
    /// An intent exists without a definite outcome. Never repeat the effect.
    Uncertain,
    /// The file does not exist.
    NotFound,
    /// Worker unavailable.
    Unavailable,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for Error {}

/// The worker enforces its own policy atomically, including at receipt lookup and publication.
/// Host checks do not protect against concurrent rebinds or claims inside the worker.
pub trait Worker: Send + Sync {
    /// Report the current authenticated workspace identity.
    fn binding(&self) -> Binding;

    /// Bind the grants to a fresh nonzero epoch and fence previous claims.
    ///
    /// # Errors
    /// Reject another binding or unauthorized grants without changing the epoch.
    fn claim(&self, expected: &Binding, grants: Grants) -> Result<u32, Error>;

    /// Opt in to atomic create. Check absence after receipt lookup in the same transaction.
    fn supports_create(&self) -> bool {
        false
    }

    /// Check the binding, epoch and grants before lookup or mutation. Journal the entire
    /// request under its binding and id. Return the exact saved reply across epochs.
    ///
    /// # Errors
    /// Fence stale epochs even on replay. Reject changed requests and stale replacements.
    /// Return [`Error::Conflict`] for a fresh create at an existing path.
    /// Report an intent without a receipt as [`Error::Uncertain`] without applying it again.
    fn execute(&self, epoch: u32, request: &Request) -> Result<Reply, Error>;
}

/// Explicit host registration. Installing `fs` alone grants no access to /w.
#[derive(Clone)]
pub struct Mount {
    /// Expected workspace, independent of the worker's current binding.
    pub binding: Binding,
    /// Maximum authority for the machine.
    pub grants: Grants,
    /// Existing authority, shared across owners.
    pub worker: Arc<dyn Worker>,
}

impl Mount {
    pub(super) fn validate(&self) -> Result<(), HostError> {
        let b = &self.binding;
        if [&b.tenant, &b.provider, &b.workspace, &b.incarnation]
            .into_iter()
            .any(String::is_empty)
        {
            return Err(HostError::Unsupported);
        }
        if !(1..=16 << 20).contains(&self.grants.max_bytes) {
            return Err(HostError::Limit);
        }
        Ok(())
    }

    pub(super) fn narrow(&self, grants: Grants) -> Result<Self, HostError> {
        if grants.rights() & !self.grants.rights() != 0 {
            return Err(HostError::Denied);
        }
        if !(1..=self.grants.max_bytes).contains(&grants.max_bytes) {
            return Err(HostError::Limit);
        }
        Ok(Self {
            grants,
            ..self.clone()
        })
    }

    fn check(&self, shared: &Shared) -> Result<(), Error> {
        if shared.lock().closed {
            return Err(Error::Closed);
        }
        if !self.grants.read || self.binding != self.worker.binding() {
            return Err(Error::Denied);
        }
        if shared.lock().closed {
            return Err(Error::Closed);
        }
        Ok(())
    }
}

impl View {
    /// Claim the live workspace for this view. A new claim fences earlier sessions.
    ///
    /// # Errors
    /// Reject closed views, missing authority, changed bindings and failed claims.
    pub fn mount(&self) -> Result<Session<'_>, Error> {
        Session::claim(self.mount.as_deref(), &self.owner)
    }
}

/// One claim borrowed from the view that authorized it.
pub struct Session<'a> {
    mount: &'a Mount,
    shared: &'a Shared,
    epoch: u32,
}

// A shell list and its Python commands share one lazy claim and one sequence of effect ids.
pub(crate) struct Script<'a> {
    mount: Option<&'a Mount>,
    shared: &'a Shared,
    session: Option<Session<'a>>,
    sequence: u32,
}

impl<'a> Script<'a> {
    pub(super) fn new(mount: Option<&'a Mount>, shared: &'a Shared) -> Self {
        Self {
            mount,
            shared,
            session: None,
            sequence: 0,
        }
    }

    // Append checks write access and size before replace can observe a revision.
    pub(super) fn check(&self, path: &str, op: Op, bytes: &[u8]) -> Result<(), Error> {
        let mount = self.mount.ok_or(Error::Denied)?;
        let access = if op == Op::Read { Op::Read } else { Op::Append };
        native::mount_check(path, access, bytes, None, mount.grants)
    }

    // Only an absent read returns None. A failed claim or mutation stays a worker error.
    pub(super) fn dispatch(
        &mut self,
        mut op: Op,
        path: String,
        bytes: Vec<u8>,
    ) -> Result<Option<Vec<u8>>, Error> {
        let session = match &self.session {
            Some(session) => session,
            None => self
                .session
                .insert(Session::claim(self.mount, self.shared)?),
        };
        let mut next_id = || {
            self.sequence = self.sequence.checked_add(1).ok_or(Error::Limit)?;
            Ok::<_, Error>(format!("sh:{}:{}", session.epoch, self.sequence))
        };
        let expected_revision = if matches!(op, Op::Replace | Op::Remove) {
            let current = session.execute(&Request {
                id: next_id()?,
                op: Op::Read,
                path: path.clone(),
                bytes: vec![],
                expected_revision: None,
            });
            match current {
                Err(Error::NotFound) if op == Op::Remove => return Ok(Some(vec![])),
                // A peer creation must conflict, never turn the write into an append.
                Err(Error::NotFound) => {
                    op = Op::Create;
                    None
                }
                result => Some(result?.revision),
            }
        } else {
            None
        };
        let request = Request {
            id: next_id()?,
            op,
            path,
            bytes,
            expected_revision,
        };
        let reply = match session.execute(&request) {
            Err(Error::NotFound) if op == Op::Read => return Ok(None),
            result => result?,
        };
        if (matches!(op, Op::Create | Op::Replace) && reply.bytes != request.bytes)
            || (op == Op::Append && !reply.bytes.ends_with(&request.bytes))
        {
            return Err(Error::Invalid);
        }
        Ok(Some(if matches!(op, Op::Read | Op::List) {
            reply.bytes
        } else {
            vec![]
        }))
    }
}

impl<'a> Session<'a> {
    pub(super) fn claim(mount: Option<&'a Mount>, shared: &'a Shared) -> Result<Self, Error> {
        if shared.lock().closed {
            return Err(Error::Closed);
        }
        let mount = mount.ok_or(Error::Denied)?;
        mount.check(shared)?;
        let epoch = mount.worker.claim(&mount.binding, mount.grants)?;
        mount.check(shared)?;
        if epoch == 0 {
            return Err(Error::Invalid);
        }
        Ok(Self {
            mount,
            shared,
            epoch,
        })
    }

    /// Execute one effect without automatic retries or a private-volume fallback.
    ///
    /// # Errors
    /// Reject invalid or unauthorized requests and receipts. Propagate worker failures.
    pub fn execute(&self, request: &Request) -> Result<Reply, Error> {
        self.mount.check(self.shared)?;
        self.mount.grants.check(request)?;
        if request.op == Op::Create && !self.mount.worker.supports_create() {
            return Err(Error::Unsupported);
        }
        let result = self.mount.worker.execute(self.epoch, request);
        self.mount.check(self.shared)?;
        let reply = result?;
        if reply.bytes.len() > self.mount.grants.max_bytes as usize {
            return Err(Error::Limit);
        }
        if reply.revision == 0 {
            return Err(Error::Invalid);
        }
        if matches!(request.op, Op::List | Op::Remove) {
            native::mount_reply(request.op, &reply.bytes)?;
        }
        Ok(reply)
    }

    /// Execute in order. Resume by passing the same requests with stable per-file ids.
    ///
    /// # Errors
    /// Stop at the first failure. The worker retains earlier receipts without rollback.
    pub fn bulk(&self, requests: &[Request]) -> Result<Vec<Reply>, Error> {
        requests
            .iter()
            .map(|request| self.execute(request))
            .collect()
    }
}
