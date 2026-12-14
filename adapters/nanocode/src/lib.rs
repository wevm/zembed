//! Conditional file operations against Nanocode's authoritative workspace store.
//! Nanocode 3bd6e6f9, crates/core/workspace-fs/src/{model,store}.rs.
//! The runtime workspace Job API has neither an observed revision nor a conditional put.

mod journal;
#[cfg(feature = "sqlite")]
pub mod sqlite;

use nanocode_gatelog::{GateStore, Session};
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Batch, Blob, Caps, Entry, Failure, Manifest, Refusal, Store};
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};
use std::time::SystemTime;
use zembed::os::mount::{Binding, Error, Grants, Op, Reply, Request, Worker};

/// One host-authenticated connection. All owners must use the same private journal directory.
pub struct Workspace {
    store: Arc<dyn Store>,
    binding: Binding,
    caps: Caps,
    ceiling: Grants,
    journal: PathBuf,
    gates: Option<Arc<dyn GateStore>>,
    session: OnceLock<Session>,
}

/// A trusted host's private runtime cache. Never distribute the underlying worker or its clones.
pub struct Handoff<T, F> {
    workspace: Workspace,
    start: F,
    cached: Option<(u32, T)>,
}

impl<T, F> Handoff<T, F> {
    /// Run one complete, synchronous host job under the publication lock.
    /// The host authorizes the job independently. Never return a future, stream or worker handle.
    ///
    /// # Errors
    /// Return journal failures outside the job result. Discard the cache on a failed job.
    pub fn run<R, E>(&mut self, job: impl FnOnce(&T) -> Result<R, E>) -> Result<Result<R, E>, Error>
    where
        F: FnMut() -> Result<T, E>,
    {
        let mut owner = journal::Locked::open(&self.workspace)?;
        let epoch = owner.runtime(self.cached.as_ref().map(|(epoch, _)| *epoch))?;
        let worker = match self.cached.take() {
            Some((held, worker)) if held == epoch => worker,
            _ => match (self.start)() {
                Ok(worker) => worker,
                Err(error) => return Ok(Err(error)),
            },
        };
        let result = job(&worker);
        if result.is_ok() {
            self.cached = Some((epoch, worker));
        }
        Ok(result)
    }
}

impl Workspace {
    /// Start a private worker on first use and after each transfer from another owner.
    /// The factory must open a fresh view of this binding's store, never clone an existing view.
    pub fn handoff<T, E, F: FnMut() -> Result<T, E>>(self, start: F) -> Handoff<T, F> {
        Handoff {
            workspace: self,
            start,
            cached: None,
        }
    }

    /// Connect to the existing store. The host must scope it to the tenant and incarnation.
    /// The directory must already exist. A fresh binding needs `provision` exactly once.
    pub fn new(
        store: Arc<dyn Store>,
        binding: Binding,
        caps: Caps,
        ceiling: Grants,
        journal: PathBuf,
    ) -> Self {
        Self {
            store,
            binding,
            caps,
            ceiling,
            journal,
            gates: None,
            session: OnceLock::new(),
        }
    }

    /// Keep effect facts in a dedicated Nanocode gate session. Select before provisioning.
    #[must_use]
    pub fn with_gates(mut self, gates: Arc<dyn GateStore>) -> Self {
        self.gates = Some(gates);
        self
    }

    /// Initialize a new binding, never a recovery. Refuse to overwrite another owner's epoch.
    ///
    /// # Errors
    /// Return the host filesystem error on failed exclusive creation or sync.
    pub fn provision(&self) -> std::io::Result<()> {
        self.provision_with_budget(128 << 20)
    }

    /// Set the binding's lifetime journal byte budget instead of the default 128 MiB.
    ///
    /// # Errors
    /// Refuse a nonempty journal or a failed sync.
    pub fn provision_with_budget(&self, bytes: u64) -> std::io::Result<()> {
        journal::provision(&self.journal, &self.binding, bytes, self.gates.as_deref())
    }

    fn dispatch(
        &self,
        owner: &journal::Locked<'_>,
        path: &str,
        request: &Request,
        limit: u32,
    ) -> Result<Reply, Error> {
        // One new lookup after a missing blob or a definite stale refusal, never a blind retry.
        for _ in 0..2 {
            let head = block_on(self.store.load(&self.binding.workspace)).map_err(unavailable)?;
            let revision = u32::try_from(head.version()).map_err(limit_error)?;
            if request.expected_revision.is_some_and(|n| n != revision) {
                return Err(Error::Conflict);
            }
            if request.op == Op::List {
                return self.list(&head, path, revision, limit);
            }
            let (mut bytes, mode) = match head.get(path) {
                None if matches!(request.op, Op::Append | Op::Create) => (Vec::new(), 0o644),
                None => return Err(Error::NotFound),
                // The batch commits against this same head. Never rebase a refused create.
                Some(_) if request.op == Op::Create => return Err(Error::Conflict),
                Some(Entry::File {
                    digest,
                    size,
                    mode,
                    link: None,
                    ..
                }) => {
                    if request.op == Op::Remove {
                        let op = nanocode_workspace_fs::Op::Remove {
                            path: path.into(),
                            recursive: false,
                        };
                        return self.commit(owner, &head, op, None);
                    }
                    if request.op == Op::Replace {
                        (Vec::new(), *mode)
                    } else {
                        if *size > u64::from(limit) {
                            return Err(Error::Limit);
                        }
                        match block_on(self.store.blob(digest)) {
                            Ok(blob)
                                if blob.digest() == digest
                                    && blob.bytes().len() as u64 == *size =>
                            {
                                (blob.bytes().to_vec(), *mode)
                            }
                            Err(Failure::Missing(_)) => continue,
                            _ => return Err(Error::Unavailable),
                        }
                    }
                }
                Some(_) => return Err(Error::Unsupported),
            };
            if request.op == Op::Read {
                return Ok(Reply { bytes, revision });
            }
            if bytes.len() + request.bytes.len() > limit as usize {
                return Err(Error::Limit);
            }
            bytes.extend_from_slice(&request.bytes);
            match self.put(owner, &head, path, mode, bytes) {
                Err(Error::Conflict) if request.op == Op::Append => (),
                result => return result,
            }
        }
        Err(Error::Conflict)
    }

    fn list(&self, head: &Manifest, path: &str, revision: u32, limit: u32) -> Result<Reply, Error> {
        if !path.is_empty() && !head.get(path).ok_or(Error::NotFound)?.is_dir() {
            return Err(Error::Unsupported);
        }
        // A pristine store has no nonzero revision to put in the receipt.
        if revision == 0 {
            return Err(Error::Unsupported);
        }
        let prefix = if path.is_empty() {
            String::new()
        } else {
            format!("{path}/")
        };
        let mut bytes = Vec::new();
        // Iterate the ordered manifest directly. Collecting all children bypasses the byte cap.
        for (key, entry) in head.entries().range(prefix.clone()..) {
            let Some(name) = key.strip_prefix(&prefix) else {
                break;
            };
            if name.starts_with('.')
                || name.contains(['/', '\\'])
                || name.chars().any(char::is_control)
                || key.len() > self.caps.path_bytes.min(4096 - 3)
                || !matches!(entry, Entry::Dir { .. } | Entry::File { link: None, .. })
            {
                continue;
            }
            if bytes.len() + name.len() + 1 > limit as usize {
                return Err(Error::Limit);
            }
            bytes.extend_from_slice(name.as_bytes());
            bytes.push(b'\n');
        }
        Ok(Reply { bytes, revision })
    }

    fn put(
        &self,
        owner: &journal::Locked<'_>,
        head: &Manifest,
        path: &str,
        mode: u32,
        bytes: Vec<u8>,
    ) -> Result<Reply, Error> {
        let blob = Blob::new(bytes.into());
        let now = SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .map_err(unavailable)?;
        let op = nanocode_workspace_fs::Op::Put {
            path: path.into(),
            digest: *blob.digest(),
            size: blob.bytes().len() as u64,
            mode,
            mtime_ns: i64::try_from(now.as_nanos()).map_err(limit_error)?,
        };
        self.commit(owner, head, op, Some(blob))
    }

    fn commit(
        &self,
        owner: &journal::Locked<'_>,
        head: &Manifest,
        op: nanocode_workspace_fs::Op,
        blob: Option<Blob>,
    ) -> Result<Reply, Error> {
        let revision = u32::try_from(head.version() + 1).map_err(limit_error)?;
        let change = head
            .apply(head.version(), &[op], &self.caps)
            .map_err(|reason| refused(&reason))?;
        let batch = Batch::new(change, |_| blob.clone()).map_err(unavailable)?;
        debug_assert_eq!(batch.change().base, head.version());
        debug_assert_eq!(batch.change().version, u64::from(revision));
        owner.before_commit()?;
        match block_on(self.store.commit(&self.binding.workspace, &batch)) {
            Ok(n) if n == u64::from(revision) => Ok(Reply {
                bytes: blob.map_or_else(Vec::new, |content| content.bytes().to_vec()),
                revision,
            }),
            Err(Failure::Refused(reason)) => Err(refused(&reason)),
            _ => Err(Error::Uncertain),
        }
    }
}

fn refused(reason: &Refusal) -> Error {
    match reason {
        Refusal::Stale { .. } => Error::Conflict,
        Refusal::FileTooLarge { .. }
        | Refusal::WorkspaceFull { .. }
        | Refusal::TooManyPaths { .. }
        | Refusal::TooManyOps { .. } => Error::Limit,
        _ => Error::Invalid,
    }
}

fn limit_error(_: std::num::TryFromIntError) -> Error {
    Error::Limit
}

fn unavailable<E>(_: E) -> Error {
    Error::Unavailable
}

impl Worker for Workspace {
    fn supports_create(&self) -> bool {
        true
    }

    fn binding(&self) -> Binding {
        self.binding.clone()
    }

    fn claim(&self, expected: &Binding, grants: Grants) -> Result<u32, Error> {
        if expected != &self.binding {
            return Err(Error::Binding);
        }
        if !grants.read
            || !self.ceiling.read
            || (grants.write && !self.ceiling.write)
            || (grants.remove && !self.ceiling.remove)
            || (grants.list && !self.ceiling.list)
        {
            return Err(Error::Denied);
        }
        if !(1..=self.ceiling.max_bytes.min(16 << 20)).contains(&grants.max_bytes) {
            return Err(Error::Limit);
        }
        journal::Locked::open(self)?.claim(grants)
    }

    fn execute(&self, epoch: u32, request: &Request) -> Result<Reply, Error> {
        let owner = journal::Locked::open(self)?;
        let mut grants = owner.grants(epoch)?;
        grants.read &= self.ceiling.read;
        grants.write &= self.ceiling.write;
        grants.remove &= self.ceiling.remove;
        grants.list &= self.ceiling.list;
        grants.max_bytes = grants.max_bytes.min(self.ceiling.max_bytes);
        grants.check(request)?;
        let path = match request.path.as_str() {
            "/w" if request.op == Op::List => "",
            path => path.strip_prefix("/w/").ok_or(Error::Denied)?,
        };
        if path.len() > self.caps.path_bytes {
            return Err(Error::Limit);
        }
        let limit = match request.op {
            Op::List => grants.max_bytes.min(65536),
            Op::Remove => 0,
            _ => grants.max_bytes,
        };
        owner.run(request, limit, |locked| {
            self.dispatch(locked, path, request, limit)
        })
    }
}
