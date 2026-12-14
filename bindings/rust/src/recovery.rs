//! Publish a single portable job through a host store. Stored owners expose no live host programs.
//! [`Os::create_stored`] and [`Os::restore_stored`] take a [`Store`] for checkpoint bytes.
//! The store grants no program access. [`Options::grants`] limits which portable programs may run.
use crate::{Os, native};
use std::{collections::BTreeMap, fmt, sync::Mutex};

pub(crate) const CAPACITY: u32 = 16 << 10;
pub(crate) const MAX_HEAD: u32 = CAPACITY - 128;

/// Only a new commit permits the caller to continue.
#[derive(Debug, PartialEq, Eq)]
pub enum Exchange {
    /// This call installed the bytes under a fresh token.
    Stored(u64),
    /// The expected token did not match.
    Conflict,
    /// An earlier call already committed these bytes.
    Replayed,
    /// The store cannot determine the outcome.
    Uncertain,
}

/// A store revision and its opaque, independent machine bytes.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Head {
    /// The store must never reuse a token for the same machine.
    pub token: u64,
    /// Portable bytes from the Zig engine.
    pub bytes: Vec<u8>,
}

/// A trusted host provides linearizable operations within one tenant.
pub trait Store {
    /// Read one coherent revision, or `None` for an absent machine.
    ///
    /// # Errors
    /// Return [`Error::Storage`] if the read fails.
    fn load(&self, id: &str) -> Result<Option<Head>, Error>;

    /// Atomically replace only the expected revision. `None` requires absence.
    /// Return a fresh token only after commit. Never retry a lost reply.
    ///
    /// # Errors
    /// Return [`Error::Storage`] for a failed commit.
    fn compare_exchange(
        &self,
        id: &str,
        expected: Option<u64>,
        bytes: &[u8],
    ) -> Result<Exchange, Error>;
}

/// Handoff within one process. Dropping the store discards all machines.
#[derive(Default)]
pub struct MemoryStore(Mutex<BTreeMap<String, Head>>);

impl Store for MemoryStore {
    fn load(&self, id: &str) -> Result<Option<Head>, Error> {
        Ok(self
            .0
            .lock()
            .map_err(|_poison| Error::Storage)?
            .get(id)
            .cloned())
    }

    fn compare_exchange(
        &self,
        id: &str,
        expected: Option<u64>,
        bytes: &[u8],
    ) -> Result<Exchange, Error> {
        if !valid(id) || bytes.is_empty() || bytes.len() > MAX_HEAD as usize {
            return Err(Error::Storage);
        }
        let mut heads = self.0.lock().map_err(|_poison| Error::Storage)?;
        if heads.get(id).map(|head| head.token) != expected {
            return Ok(Exchange::Conflict);
        }
        let token = expected
            .unwrap_or_default()
            .checked_add(1)
            .ok_or(Error::Storage)?;
        heads.insert(
            id.into(),
            Head {
                token,
                bytes: bytes.to_vec(),
            },
        );
        Ok(Exchange::Stored(token))
    }
}

/// Machine identity and ceilings for creation, restore or fork.
#[derive(Clone, Copy)]
pub struct Options<'a> {
    /// Defaults to `default`. Names contain 1 to 64 ASCII letters, digits, `_` or `-`.
    pub id: &'a str,
    /// Defaults to 100,000. Restore cannot replenish fuel.
    pub fuel: u32,
    /// Mask from 0 to 15. `cat` requires 1, `pipe` 3, `python` 4 and `sh` 8.
    /// Defaults to no grants.
    pub grants: u32,
}

impl Default for Options<'_> {
    fn default() -> Self {
        Self {
            id: "default",
            fuel: 100_000,
            grants: 0,
        }
    }
}

/// Restrictions for the current machine. Neither field can widen an earlier scope.
#[derive(Clone, Copy)]
pub struct Scope {
    /// Total ceiling from 1 to 1,000,000, including fuel already spent.
    pub fuel: u32,
    /// Mask from 0 to 15, intersected with the stored grants.
    pub grants: u32,
}

/// Host permission to replace an owner without a clean handoff.
#[derive(Clone, Copy, Default)]
pub enum Claim {
    /// Require a released job or retained receipt.
    #[default]
    Released,
    /// The host explicitly authorizes replacement after a crash.
    Takeover,
}

/// A command and its entire finite stdin.
#[derive(Clone, Copy)]
pub struct Spawn<'a> {
    /// Stable job name with the same syntax as a machine ID.
    pub id: &'a str,
    /// Either `cat` or `pipe`.
    pub name: &'a str,
    /// Up to 4096 bytes.
    pub stdin: &'a [u8],
}

/// A portable script with no stdin or host access.
#[derive(Clone, Copy)]
pub struct SpawnScript<'a> {
    /// Stable job name with the same syntax as a machine ID.
    pub id: &'a str,
    /// Either `python` or `sh`.
    pub name: &'a str,
    /// Up to 4096 bytes of source in the portable subset.
    pub source: &'a [u8],
}

/// Job state at a committed checkpoint.
#[derive(Debug, PartialEq, Eq)]
pub enum Status {
    /// Another reservation may advance the job.
    Running,
    /// The job finished normally.
    Exited,
    /// The job reached its fuel ceiling.
    Limited,
    /// The owner stopped the job.
    Cancelled,
    /// The interpreter reported a runtime error.
    Failed,
}

/// Independent report from the owner's last committed checkpoint.
#[derive(Debug, PartialEq, Eq)]
pub struct Job {
    /// Progress or final outcome.
    pub status: Status,
    /// Total charge across all owners.
    pub fuel: u32,
    /// Output bytes through this checkpoint.
    pub stdout: Vec<u8>,
}

/// Admission, progress or publication failure.
#[derive(Debug, PartialEq, Eq)]
pub enum Error {
    /// The machine cannot accept this operation now.
    Busy,
    /// An input violates the recovery contract.
    Invalid,
    /// A bound prevents the operation.
    Limited,
    /// The engine cannot save this program.
    NotCheckpointable,
    /// The machine or job does not exist.
    NotFound,
    /// Another owner won publication or this handle no longer owns the machine.
    OwnershipLost,
    /// The host did not grant the required command.
    PermissionDenied,
    /// The store failed or returned an invalid head.
    Storage,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "recovery: {self:?}")
    }
}

impl std::error::Error for Error {}

/// The stored owner has no access to JavaScript, files or host tools.
/// Drop releases only local state. Use [`Machine::suspend`] for a planned handoff.
pub struct Machine<'a> {
    store: &'a dyn Store,
    options: Options<'a>,
    head: Option<Head>,
    buffer: Vec<u8>,
}

// Wire order follows Op in src/recovery/bridge.zig.
#[derive(Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
enum Op {
    Create,
    Cat,
    Reserve,
    Advance,
    Suspend,
    Restore,
    Inspect,
    Takeover,
    Cancel,
    Pipe,
    Scope,
    Fork,
    Python,
    Sh,
}

fn valid(id: &str) -> bool {
    (1..=64).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

impl Os {
    /// Create a new machine without replacing any existing head.
    ///
    /// # Errors
    /// Rejects invalid options, an existing machine or storage failure.
    pub fn create_stored<'a>(
        store: &'a dyn Store,
        options: Options<'a>,
    ) -> Result<Machine<'a>, Error> {
        let mut machine = Machine::open(store, options)?;
        machine.publish(Op::Create, None)?;
        Ok(machine)
    }

    /// Validate and claim exactly the selected machine in this store.
    /// The caller must supply the job's grants. Restore cannot widen the stored scope.
    ///
    /// # Errors
    /// Rejects an absent, incompatible or busy head and any failed publication.
    pub fn restore_stored<'a>(
        store: &'a dyn Store,
        options: Options<'a>,
        claim: Claim,
    ) -> Result<Machine<'a>, Error> {
        let mut machine = Machine::open(store, options)?;
        machine.head = Some(store.load(options.id)?.ok_or(Error::NotFound)?);
        machine.publish(
            match claim {
                Claim::Released => Op::Restore,
                Claim::Takeover => Op::Takeover,
            },
            None,
        )?;
        Ok(machine)
    }
}

impl<'a> Machine<'a> {
    fn open(store: &'a dyn Store, options: Options<'a>) -> Result<Self, Error> {
        if !valid(options.id) || !(1..=1_000_000).contains(&options.fuel) || options.grants > 15 {
            return Err(Error::Invalid);
        }
        Ok(Self {
            store,
            options,
            head: None,
            buffer: vec![0; CAPACITY as usize],
        })
    }

    /// Return the selected machine name.
    pub fn id(&self) -> &str {
        self.options.id
    }

    /// Permanently narrow this idle or running machine, including future restores.
    ///
    /// # Errors
    /// Rejects invalid bounds, lost grants the job needs, insufficient fuel or a failed commit.
    pub fn scope(&mut self, scope: Scope) -> Result<(), Error> {
        let options = Options {
            id: self.options.id,
            fuel: scope.fuel,
            grants: scope.grants,
        };
        let bytes = self.run(Op::Scope, None, options)?.to_vec();
        self.commit(bytes)
    }

    /// Copy this idle or running checkpoint to a new machine in the same store.
    /// The child inherits the charge and cannot exceed either set of ceilings.
    ///
    /// # Errors
    /// Rejects a stale source, invalid restrictions, an occupied name or a failed commit.
    pub fn fork<'b>(&mut self, options: Options<'b>) -> Result<Machine<'b>, Error>
    where
        'a: 'b,
    {
        let mut child = Machine::open(self.store, options)?;
        self.fence()?;
        let bytes = self
            .run(Op::Fork, Some((options.id, &[])), options)?
            .to_vec();
        child.commit(bytes)?;
        Ok(child)
    }

    /// Publish the machine's only job before any work starts.
    ///
    /// # Errors
    /// Rejects invalid or unsupported commands, insufficient grants and a second job.
    pub fn spawn(&mut self, command: Spawn<'_>) -> Result<(), Error> {
        if self.head.is_none() {
            return Err(Error::OwnershipLost);
        }
        let op = match command.name {
            "cat" => Op::Cat,
            "pipe" => Op::Pipe,
            _ => return Err(Error::NotCheckpointable),
        };
        self.publish(op, Some((command.id, command.stdin)))
    }

    /// Publish a script for the portable engine without invoking a host interpreter.
    ///
    /// # Errors
    /// Returns [`Error::NotCheckpointable`] for unsupported source. Rejects invalid inputs,
    /// unknown programs, insufficient grants, a second job or a failed publication.
    pub fn spawn_script(&mut self, script: SpawnScript<'_>) -> Result<(), Error> {
        if self.head.is_none() {
            return Err(Error::OwnershipLost);
        }
        let op = match script.name {
            "python" => Op::Python,
            "sh" => Op::Sh,
            _ => return Err(Error::NotCheckpointable),
        };
        self.publish(op, Some((script.id, script.source)))
    }

    /// Commit a reservation before advancing one slice and publishing its checkpoint.
    ///
    /// # Errors
    /// Rejects a non-running job or a failed publication.
    pub fn step(&mut self) -> Result<(), Error> {
        self.publish(Op::Reserve, None)?;
        self.publish(Op::Advance, None)
            .inspect_err(|_| self.head = None)
    }

    /// Release the checkpoint and retire this owner.
    ///
    /// # Errors
    /// Rejects an invalid handoff or a failed publication.
    pub fn suspend(&mut self) -> Result<(), Error> {
        self.publish(Op::Suspend, None)?;
        self.head = None;
        Ok(())
    }

    /// Publish cancellation of the current job.
    ///
    /// # Errors
    /// Rejects an invalid transition or a failed publication.
    pub fn cancel(&mut self) -> Result<(), Error> {
        self.publish(Op::Cancel, None)
    }

    /// Verify the current token before inspecting the local checkpoint.
    ///
    /// # Errors
    /// Rejects an invalid ID, a missing job or a retired owner.
    pub fn get_job(&mut self, id: &str) -> Result<Job, Error> {
        if self.head.is_none() {
            return Err(Error::OwnershipLost);
        }
        if !valid(id) {
            return Err(Error::Invalid);
        }
        self.fence()?;
        let [state, a, b, c, d, stdout @ ..] =
            self.run(Op::Inspect, Some((id, &[])), self.options)?
        else {
            return Err(Error::Storage);
        };
        let status = match state {
            0 => Status::Running,
            1 => Status::Exited,
            2 => Status::Limited,
            3 => Status::Cancelled,
            4 => Status::Failed,
            _ => return Err(Error::Storage),
        };
        Ok(Job {
            status,
            fuel: u32::from_le_bytes([*a, *b, *c, *d]),
            stdout: stdout.to_vec(),
        })
    }

    /// Advance until the job reaches a terminal receipt.
    ///
    /// # Errors
    /// Returns inspection or progress failures without retrying a lost commit.
    pub fn wait(&mut self, id: &str) -> Result<Job, Error> {
        let mut job = self.get_job(id)?;
        for _ in 0..self.options.fuel {
            if job.status != Status::Running {
                return Ok(job);
            }
            self.step()?;
            job = self.get_job(id)?;
        }
        if job.status == Status::Running {
            return Err(Error::Limited);
        }
        Ok(job)
    }

    fn fence(&mut self) -> Result<(), Error> {
        let head = self.head.as_ref().ok_or(Error::OwnershipLost)?;
        let error = match self.store.load(self.id())? {
            Some(current) if current == *head => return Ok(()),
            Some(current) if current.token == head.token => Error::Storage,
            _ => Error::OwnershipLost,
        };
        self.head = None;
        Err(error)
    }

    fn publish(&mut self, op: Op, input: Option<(&str, &[u8])>) -> Result<(), Error> {
        let bytes = self.run(op, input, self.options)?.to_vec();
        self.commit(bytes)
    }

    fn commit(&mut self, bytes: Vec<u8>) -> Result<(), Error> {
        // Retire before CAS. Even an uncertain result must not permit a retry.
        let expected = self.head.take().map(|head| head.token);
        let Exchange::Stored(token) = self.store.compare_exchange(self.id(), expected, &bytes)?
        else {
            return Err(Error::OwnershipLost);
        };
        if Some(token) == expected {
            return Err(Error::Storage);
        }
        self.head = Some(Head { token, bytes });
        Ok(())
    }

    fn run(
        &mut self,
        op: Op,
        input: Option<(&str, &[u8])>,
        limits: Options<'_>,
    ) -> Result<&[u8], Error> {
        let head = match &self.head {
            Some(head) => head.bytes.as_slice(),
            None if op == Op::Create => &[],
            None => return Err(Error::OwnershipLost),
        };
        let payload = input.map_or(&[][..], |(_, bytes)| bytes);
        if head.len() > MAX_HEAD as usize {
            return Err(Error::Storage);
        }
        if payload.len() > 4096 || head.len() + payload.len() > MAX_HEAD as usize {
            return Err(Error::Invalid);
        }
        let (names, body) = self.buffer.split_at_mut(128);
        names.fill(0);
        names
            .get_mut(..self.options.id.len())
            .ok_or(Error::Invalid)?
            .copy_from_slice(self.options.id.as_bytes());
        if let Some((job, _)) = input {
            if !valid(job) {
                return Err(Error::Invalid);
            }
            names
                .get_mut(64..64 + job.len())
                .ok_or(Error::Invalid)?
                .copy_from_slice(job.as_bytes());
        }
        body.get_mut(..head.len())
            .ok_or(Error::Storage)?
            .copy_from_slice(head);
        body.get_mut(head.len()..head.len() + payload.len())
            .ok_or(Error::Storage)?
            .copy_from_slice(payload);
        let head_len = u32::try_from(head.len()).map_err(|_overflow| Error::Storage)?;
        let input_len = u32::try_from(payload.len()).map_err(|_overflow| Error::Invalid)?;
        native::recover(&mut self.buffer, op as u32, head_len, input_len, limits)
    }
}
