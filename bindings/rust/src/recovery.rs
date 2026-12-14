//! Publish a single portable job through a host store. Stored owners expose no live host programs.
//! [`Os::create_stored`] and [`Os::restore_stored`] take a [`Store`] for checkpoint bytes.
//! The store grants no program access. [`Options::grants`] limits which portable programs may run.
use crate::{Os, native};
use std::{collections::BTreeMap, fmt, sync::Mutex};

pub(crate) const CAPACITY: u32 = 50 << 10;
const MAX_SNAPSHOT: usize = 16 << 10;
const MAX_BATCH_SNAPSHOT: usize = 20 << 10;
const MAX_FILE_BYTES: u32 = 12 << 10;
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
    /// Mask from 0 to 31. `cat` requires 1, `pipe` 3, `python` 4 and `sh` 8.
    /// Bit 16 permits effect checkpoints, not host dispatch. Defaults to no grants.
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
    /// Mask from 0 to 31, intersected with the stored grants.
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

/// A portable Python job with explicit file requests. Requires grants 4 and 16.
#[derive(Clone, Copy)]
pub struct SpawnPythonFiles<'a> {
    /// Stable job name.
    pub id: &'a str,
    /// Nonzero host token for the invocation, tenant, workspace, source and revision.
    pub binding: [u8; 32],
    /// Permit read requests, subject to host approval.
    pub read: bool,
    /// Permit write and append requests, subject to host approval.
    pub write: bool,
    /// Portable Python source, 1 to 4096 UTF-8 bytes.
    pub source: &'a str,
}

/// Requested file operation.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[repr(u8)]
pub enum PythonFileKind {
    /// Read the file.
    Read,
    /// Create or replace the file.
    Write,
    /// Append to the file.
    Append,
}

/// Publication state of a pending file request.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PythonFilePhase {
    /// The host may approve this request.
    Intent,
    /// The host must not repeat this dispatch.
    Accepted,
}

/// An independent copy of the pending request, never permission to dispatch.
#[derive(Debug, PartialEq, Eq)]
pub struct PythonFile {
    /// Invocation token from the host.
    pub binding: [u8; 32],
    /// Identifier within this job.
    pub call: u32,
    /// Requested operation.
    pub kind: PythonFileKind,
    /// Guest path, not a trusted host path.
    pub path: String,
    /// Write or append bytes, empty for a read.
    pub data: Vec<u8>,
    /// Last committed phase.
    pub phase: PythonFilePhase,
}

/// The exact file request the host approves for one dispatch.
#[derive(Clone, Copy)]
pub struct AcceptPythonFile<'a> {
    /// Stable job name.
    pub id: &'a str,
    /// Trusted invocation token.
    pub binding: [u8; 32],
    /// Pending call identifier.
    pub call: u32,
    /// Approved operation.
    pub kind: PythonFileKind,
    /// Approved guest path.
    pub path: &'a str,
    /// Approved payload, empty for a read.
    pub data: &'a [u8],
}

/// Host outcome of one accepted file call.
#[derive(Clone, Copy)]
#[repr(u8)]
pub enum PythonFileStatus {
    /// The operation succeeded.
    Ok,
    /// The file does not exist.
    Missing,
    /// The host refused access.
    Denied,
    /// The outcome is unknown. Never repeat the operation.
    Uncertain,
}

/// The result of one accepted file request.
#[derive(Clone, Copy)]
pub struct RecordPythonFile<'a> {
    /// Stable job name.
    pub id: &'a str,
    /// Trusted invocation token.
    pub binding: [u8; 32],
    /// Accepted call identifier.
    pub call: u32,
    /// Host outcome.
    pub status: PythonFileStatus,
    /// Up to 4096 UTF-8 bytes for a successful read, otherwise empty.
    pub data: &'a [u8],
}

/// A trusted manual JavaScript cell with exactly one pending tool call.
#[derive(Clone, Copy)]
pub struct CheckpointCell<'a> {
    /// Stable job name with the same syntax as a machine ID.
    pub id: &'a str,
    /// Nonzero pending call identifier.
    pub call: u32,
    /// Tool name with the same syntax as a machine ID.
    pub tool: &'a str,
    /// Opaque snapshot from the trusted host, 1 to 16,384 bytes.
    pub snapshot: &'a [u8],
    /// Exact UTF-8 JSON input, 1 to 256 bytes.
    pub arguments: &'a [u8],
}

/// The exact checkpoint the host authorizes for one dispatch.
pub type AcceptEffect<'a> = CheckpointCell<'a>;

/// An answer for the accepted call.
#[derive(Clone, Copy)]
pub struct RecordEffect<'a> {
    /// Stable job name.
    pub id: &'a str,
    /// Nonzero accepted call identifier.
    pub call: u32,
    /// Opaque result, 1 to 512 bytes.
    pub reply: &'a [u8],
}

/// One pending call in the host's approved order.
#[derive(Clone, Copy)]
pub struct BatchCall<'a> {
    /// Unique nonzero identifier within the batch.
    pub call: u32,
    /// Tool name with the same syntax as a machine ID.
    pub tool: &'a str,
    /// Exact UTF-8 JSON input, 1 to 256 bytes.
    pub arguments: &'a [u8],
}

/// A trusted cell with two to eight pending calls.
#[derive(Clone, Copy)]
pub struct CheckpointBatch<'a> {
    /// Stable job name.
    pub id: &'a str,
    /// Opaque cell snapshot, 1 to 20,480 bytes.
    pub snapshot: &'a [u8],
    /// Every pending call, in input order.
    pub calls: &'a [BatchCall<'a>],
}

/// The exact batch that the host authorizes for dispatch.
pub type AcceptBatch<'a> = CheckpointBatch<'a>;

/// An answer to one accepted batch call.
pub type RecordReply<'a> = RecordEffect<'a>;

/// A trusted snapshot after delivery of the next recorded reply.
#[derive(Clone, Copy)]
pub struct AdvanceBatch<'a> {
    /// Stable job name.
    pub id: &'a str,
    /// Identifier at the current receipt cursor.
    pub call: u32,
    /// Opaque cell snapshot, 1 to 20,480 bytes.
    pub snapshot: &'a [u8],
}

/// Progress of a host effect or batch.
#[derive(Debug, PartialEq, Eq)]
pub enum Phase {
    /// The host has not accepted the call.
    Intent,
    /// At least one accepted call lacks a reply. Never dispatch again.
    Uncertain,
    /// The host committed every reply.
    Recorded,
}

/// Independent copy of the manual cell and its effect receipt.
#[derive(Debug, PartialEq, Eq)]
pub struct Cell {
    /// Effect progress at this checkpoint.
    pub phase: Phase,
    /// Total charge across all owners.
    pub fuel: u32,
    /// Pending call identifier.
    pub call: u32,
    /// Pending tool name.
    pub tool: String,
    /// Opaque JavaScript snapshot.
    pub snapshot: Vec<u8>,
    /// Exact JSON input bytes.
    pub arguments: Vec<u8>,
    /// Empty unless the host committed a reply.
    pub reply: Vec<u8>,
}

/// Independent copy of a batch request entry.
#[derive(Debug, PartialEq, Eq)]
pub struct SavedCall {
    /// Pending identifier at admission.
    pub call: u32,
    /// Approved tool name.
    pub tool: String,
    /// Exact input bytes.
    pub arguments: Vec<u8>,
}

/// Independent copy of a committed reply.
#[derive(Debug, PartialEq, Eq)]
pub struct BatchReply {
    /// Identifier of the call that produced this result.
    pub call: u32,
    /// Opaque reply bytes.
    pub reply: Vec<u8>,
}

/// Independent copy of a batch and its ordered receipts.
#[derive(Debug, PartialEq, Eq)]
pub struct Batch {
    /// Only a recorded batch permits delivery.
    pub phase: Phase,
    /// Total charge across owners.
    pub fuel: u32,
    /// Number of replies already present in the snapshot.
    pub cursor: u32,
    /// Latest trusted cell snapshot.
    pub snapshot: Vec<u8>,
    /// All calls in input order.
    pub calls: Vec<SavedCall>,
    /// All replies in receipt order, including the delivered prefix.
    pub replies: Vec<BatchReply>,
}

impl CheckpointBatch<'_> {
    fn encode(self) -> Result<Vec<u8>, Error> {
        if !(2..=8).contains(&self.calls.len())
            || !(1..=MAX_BATCH_SNAPSHOT).contains(&self.snapshot.len())
        {
            return Err(Error::Invalid);
        }
        let mut bytes =
            Vec::with_capacity(16 + self.calls.len() * (72 + 256) + self.snapshot.len());
        let count = u32::try_from(self.calls.len()).map_err(|_| Error::Invalid)?;
        let size = u32::try_from(self.snapshot.len()).map_err(|_| Error::Invalid)?;
        bytes.extend_from_slice(&count.to_le_bytes());
        bytes.extend_from_slice(&[0; 8]);
        bytes.extend_from_slice(&size.to_le_bytes());
        for (index, call) in self.calls.iter().enumerate() {
            if self.calls.iter().take(index).any(|c| c.call == call.call) {
                return Err(Error::Invalid);
            }
            bytes.extend_from_slice(&call.header()?);
            let len = u32::try_from(call.arguments.len()).map_err(|_| Error::Invalid)?;
            bytes.extend_from_slice(&len.to_le_bytes());
            bytes.extend_from_slice(call.arguments);
        }
        bytes.extend_from_slice(self.snapshot);
        Ok(bytes)
    }
}

impl CheckpointCell<'_> {
    fn header(self) -> Result<[u8; 68], Error> {
        if !(1..=MAX_SNAPSHOT).contains(&self.snapshot.len()) {
            return Err(Error::Invalid);
        }
        BatchCall {
            call: self.call,
            tool: self.tool,
            arguments: self.arguments,
        }
        .header()
    }
}

impl BatchCall<'_> {
    fn header(self) -> Result<[u8; 68], Error> {
        if self.call == 0 || !valid(self.tool) || !(1..=256).contains(&self.arguments.len()) {
            return Err(Error::Invalid);
        }
        let mut bytes = [0; 68];
        let (call, tool) = bytes.split_at_mut(4);
        call.copy_from_slice(&self.call.to_le_bytes());
        tool.get_mut(..self.tool.len())
            .ok_or(Error::Invalid)?
            .copy_from_slice(self.tool.as_bytes());
        Ok(bytes)
    }
}

fn phase(byte: u8) -> Result<Phase, Error> {
    match byte {
        0 => Ok(Phase::Intent),
        1 => Ok(Phase::Uncertain),
        2 => Ok(Phase::Recorded),
        _ => Err(Error::Storage),
    }
}

fn word(bytes: &mut &[u8]) -> Result<u32, Error> {
    let (value, rest) = bytes.split_first_chunk().ok_or(Error::Storage)?;
    *bytes = rest;
    Ok(u32::from_le_bytes(*value))
}

fn field(bytes: &mut &[u8], max: u32) -> Result<Vec<u8>, Error> {
    let size = word(bytes)?;
    if !(1..=max).contains(&size) {
        return Err(Error::Storage);
    }
    let (value, rest) = bytes
        .split_at_checked(size as usize)
        .ok_or(Error::Storage)?;
    *bytes = rest;
    Ok(value.to_vec())
}

impl Batch {
    fn decode(bytes: &[u8]) -> Result<Self, Error> {
        let (tag, mut bytes) = bytes.split_first().ok_or(Error::Storage)?;
        let phase = phase(*tag)?;
        let fuel = word(&mut bytes)?;
        let count = word(&mut bytes)?;
        let cursor = word(&mut bytes)?;
        let received = word(&mut bytes)?;
        let size = word(&mut bytes)? as usize;
        if !(2..=8).contains(&count)
            || !(1..=MAX_BATCH_SNAPSHOT).contains(&size)
            || received > count
            || cursor > received
            || (phase == Phase::Recorded) != (received == count)
            || (phase == Phase::Intent && received != 0)
            || (phase != Phase::Recorded && cursor != 0)
        {
            return Err(Error::Storage);
        }
        let mut calls = Vec::with_capacity(count as usize);
        for _ in 0..count {
            let call = word(&mut bytes)?;
            let (name, rest) = bytes.split_first_chunk::<64>().ok_or(Error::Storage)?;
            bytes = rest;
            let tool = std::str::from_utf8(name)
                .map_err(|_| Error::Storage)?
                .trim_end_matches('\0');
            if call == 0 || !valid(tool) || calls.iter().any(|c: &SavedCall| c.call == call) {
                return Err(Error::Storage);
            }
            calls.push(SavedCall {
                call,
                tool: tool.into(),
                arguments: field(&mut bytes, 256)?,
            });
        }
        let (snapshot, mut bytes) = bytes.split_at_checked(size).ok_or(Error::Storage)?;
        let mut replies = Vec::with_capacity(received as usize);
        for _ in 0..received {
            let call = word(&mut bytes)?;
            if !calls.iter().any(|c| c.call == call)
                || replies.iter().any(|r: &BatchReply| r.call == call)
            {
                return Err(Error::Storage);
            }
            replies.push(BatchReply {
                call,
                reply: field(&mut bytes, 512)?,
            });
        }
        if !bytes.is_empty() {
            return Err(Error::Storage);
        }
        Ok(Self {
            phase,
            fuel,
            cursor,
            snapshot: snapshot.to_vec(),
            calls,
            replies,
        })
    }
}

impl Cell {
    fn decode(bytes: &[u8]) -> Result<Self, Error> {
        let (tag, bytes) = bytes.split_first().ok_or(Error::Storage)?;
        let phase = phase(*tag)?;
        let (fuel, bytes) = bytes.split_first_chunk().ok_or(Error::Storage)?;
        let (call, bytes) = bytes.split_first_chunk().ok_or(Error::Storage)?;
        let (tool, bytes) = bytes.split_first_chunk::<64>().ok_or(Error::Storage)?;
        let tool = std::str::from_utf8(tool)
            .map_err(|_| Error::Storage)?
            .trim_end_matches('\0');
        let (size, bytes) = bytes.split_first_chunk().ok_or(Error::Storage)?;
        let (args, bytes) = bytes.split_first_chunk().ok_or(Error::Storage)?;
        let (snapshot, tail) = bytes
            .split_at_checked(u32::from_le_bytes(*size) as usize)
            .ok_or(Error::Storage)?;
        let (arguments, reply) = tail
            .split_at_checked(u32::from_le_bytes(*args) as usize)
            .ok_or(Error::Storage)?;
        if !valid(tool)
            || u32::from_le_bytes(*call) == 0
            || !(1..=MAX_SNAPSHOT).contains(&snapshot.len())
            || !(1..=256).contains(&arguments.len())
            || reply.len() > 512
            || (phase == Phase::Recorded) == reply.is_empty()
        {
            return Err(Error::Storage);
        }
        Ok(Self {
            phase,
            fuel: u32::from_le_bytes(*fuel),
            call: u32::from_le_bytes(*call),
            tool: tool.into(),
            snapshot: snapshot.to_vec(),
            arguments: arguments.to_vec(),
            reply: reply.to_vec(),
        })
    }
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
pub(crate) enum Op {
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
    CheckpointCell,
    AcceptEffect,
    RecordEffect,
    GetCell,
    CheckpointBatch,
    AcceptBatch,
    RecordReply,
    AdvanceBatch,
    GetBatch,
    SpawnPythonFiles,
    GetPythonFile,
    AcceptPythonFile,
    RecordPythonFile,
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
        if !valid(options.id) || !(1..=1_000_000).contains(&options.fuel) || options.grants > 31 {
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

    /// Publish a Python job that can request host file operations but cannot fork.
    ///
    /// # Errors
    /// Rejects invalid inputs, unsupported source, insufficient grants or a failed publication.
    pub fn spawn_python_files(&mut self, script: SpawnPythonFiles<'_>) -> Result<(), Error> {
        if script.binding == [0; 32] || !(1..=4096).contains(&script.source.len()) {
            return Err(Error::Invalid);
        }
        let mut bytes = Vec::with_capacity(33 + script.source.len());
        bytes.extend(script.binding);
        bytes.push(u8::from(script.read) | (u8::from(script.write) << 1));
        bytes.extend_from_slice(script.source.as_bytes());
        self.publish(Op::SpawnPythonFiles, Some((script.id, &bytes)))
    }

    /// Inspect a pending file request without authorizing dispatch. Returns `None` between calls.
    ///
    /// # Errors
    /// Rejects a stale owner, an invalid job or malformed storage.
    pub fn get_python_file(&mut self, id: &str) -> Result<Option<PythonFile>, Error> {
        self.fence()?;
        let bytes = self.run(Op::GetPythonFile, Some((id, &[])), self.options)?;
        let Some((phase, request)) = bytes.split_first() else {
            return Ok(None);
        };
        let phase = match phase {
            0 => PythonFilePhase::Intent,
            1 => PythonFilePhase::Accepted,
            _ => return Err(Error::Storage),
        };
        let (binding, mut input) = request.split_first_chunk().ok_or(Error::Storage)?;
        let call = word(&mut input)?;
        let (kind, mut data) = input.split_first().ok_or(Error::Storage)?;
        let kind = match kind {
            0 => PythonFileKind::Read,
            1 => PythonFileKind::Write,
            2 => PythonFileKind::Append,
            _ => return Err(Error::Storage),
        };
        let path = String::from_utf8(field(&mut data, 4096)?).map_err(|_utf8| Error::Storage)?;
        if call == 0 || path.len() + data.len() > MAX_FILE_BYTES as usize {
            return Err(Error::Storage);
        }
        Ok(Some(PythonFile {
            binding: *binding,
            call,
            kind,
            path,
            data: data.to_vec(),
            phase,
        }))
    }

    /// Commit the exact request after independent host approval. Only success permits one dispatch.
    ///
    /// # Errors
    /// Rejects mismatched or duplicate requests and failed publications.
    pub fn accept_python_file(&mut self, request: AcceptPythonFile<'_>) -> Result<(), Error> {
        if request.call == 0
            || !(1..=4096).contains(&request.path.len())
            || request.data.len() > MAX_FILE_BYTES as usize - request.path.len()
        {
            return Err(Error::Invalid);
        }
        self.fence()?;
        let len = u32::try_from(request.path.len()).map_err(|_overflow| Error::Invalid)?;
        let mut bytes = Vec::with_capacity(41 + request.path.len() + request.data.len());
        bytes.extend(request.binding);
        bytes.extend(request.call.to_le_bytes());
        bytes.push(request.kind as u8);
        bytes.extend(len.to_le_bytes());
        bytes.extend_from_slice(request.path.as_bytes());
        bytes.extend_from_slice(request.data);
        self.publish(Op::AcceptPythonFile, Some((request.id, &bytes)))
    }

    /// Commit the accepted call's outcome before Python continues.
    ///
    /// # Errors
    /// Rejects invalid results, calls without acceptance and failed publications.
    pub fn record_python_file(&mut self, result: RecordPythonFile<'_>) -> Result<(), Error> {
        if result.call == 0 || result.data.len() > 4096 {
            return Err(Error::Invalid);
        }
        let mut bytes = Vec::with_capacity(37 + result.data.len());
        bytes.extend(result.binding);
        bytes.extend(result.call.to_le_bytes());
        bytes.push(result.status as u8);
        bytes.extend_from_slice(result.data);
        self.publish(Op::RecordPythonFile, Some((result.id, &bytes)))
    }

    /// Store one trusted manual snapshot and its pending call without invoking the tool.
    /// The host must verify that the call and arguments match the snapshot.
    ///
    /// # Errors
    /// Rejects invalid inputs, insufficient grants, a second job or a failed publication.
    pub fn checkpoint_cell(&mut self, request: CheckpointCell<'_>) -> Result<(), Error> {
        let header = request.header()?;
        let mut bytes = Vec::with_capacity(72 + request.snapshot.len() + request.arguments.len());
        bytes.extend_from_slice(&header);
        let size = u32::try_from(request.snapshot.len()).map_err(|_| Error::Invalid)?;
        bytes.extend_from_slice(&size.to_le_bytes());
        bytes.extend_from_slice(request.snapshot);
        bytes.extend_from_slice(request.arguments);
        self.publish(Op::CheckpointCell, Some((request.id, &bytes)))
    }

    /// Charge one fuel unit for the exact intent the host authorizes.
    /// Only fresh success permits one host dispatch. Never retry an uncertain outcome.
    ///
    /// # Errors
    /// Rejects substitutions, repeated acceptance, stale ownership or a failed publication.
    pub fn accept_effect(&mut self, request: AcceptEffect<'_>) -> Result<(), Error> {
        let header = request.header()?;
        let cell = match self.get_cell(request.id) {
            Err(Error::NotFound) => return Err(Error::PermissionDenied),
            result => result?,
        };
        if cell.call != request.call
            || cell.tool != request.tool
            || cell.snapshot != request.snapshot
            || cell.arguments != request.arguments
        {
            return Err(Error::PermissionDenied);
        }
        self.publish(Op::AcceptEffect, Some((request.id, &header)))
    }

    /// Commit the reply without running the cell or the tool.
    ///
    /// # Errors
    /// Rejects invalid inputs, a missing acceptance, lost ownership or a failed publication.
    pub fn record_effect(&mut self, result: RecordEffect<'_>) -> Result<(), Error> {
        self.record(Op::RecordEffect, result)
    }

    fn record(&mut self, op: Op, result: RecordEffect<'_>) -> Result<(), Error> {
        if result.call == 0 || !(1..=512).contains(&result.reply.len()) {
            return Err(Error::Invalid);
        }
        let mut bytes = Vec::with_capacity(4 + result.reply.len());
        bytes.extend_from_slice(&result.call.to_le_bytes());
        bytes.extend_from_slice(result.reply);
        self.publish(op, Some((result.id, &bytes)))
    }

    /// Verify ownership and return the committed cell without advancing it.
    ///
    /// # Errors
    /// Rejects an invalid ID, missing cell, stale owner or corrupt report.
    pub fn get_cell(&mut self, id: &str) -> Result<Cell, Error> {
        self.fence()?;
        Cell::decode(self.run(Op::GetCell, Some((id, &[])), self.options)?)
    }

    /// Store all pending calls without dispatch. The host verifies the snapshot and calls.
    ///
    /// # Errors
    /// Rejects invalid inputs, insufficient grants, a second job or a failed commit.
    pub fn checkpoint_batch(&mut self, request: CheckpointBatch<'_>) -> Result<(), Error> {
        self.publish(Op::CheckpointBatch, Some((request.id, &request.encode()?)))
    }

    /// Charge the entire approved batch once. Only fresh success permits host dispatch.
    ///
    /// # Errors
    /// Rejects substitutions, insufficient fuel, repeated acceptance or a failed commit.
    pub fn accept_batch(&mut self, request: AcceptBatch<'_>) -> Result<(), Error> {
        let bytes = request.encode()?;
        self.fence()?;
        self.publish(Op::AcceptBatch, Some((request.id, &bytes)))
    }

    /// Append one reply in receipt order. Never retry a lost commit.
    ///
    /// # Errors
    /// Rejects unknown calls, duplicates, invalid phases or a failed commit.
    pub fn record_reply(&mut self, result: RecordReply<'_>) -> Result<(), Error> {
        self.record(Op::RecordReply, result)
    }

    /// Commit the snapshot after resolving one reply in receipt order.
    ///
    /// # Errors
    /// Rejects missing replies, a wrong call, an invalid snapshot or a failed commit.
    pub fn advance_batch(&mut self, advance: AdvanceBatch<'_>) -> Result<(), Error> {
        if advance.call == 0 || !(1..=MAX_BATCH_SNAPSHOT).contains(&advance.snapshot.len()) {
            return Err(Error::Invalid);
        }
        let mut bytes = Vec::with_capacity(4 + advance.snapshot.len());
        bytes.extend_from_slice(&advance.call.to_le_bytes());
        bytes.extend_from_slice(advance.snapshot);
        self.publish(Op::AdvanceBatch, Some((advance.id, &bytes)))
    }

    /// Verify ownership and inspect the entire batch without advancing the cursor.
    ///
    /// # Errors
    /// Rejects an invalid ID, missing batch, stale owner or corrupt report.
    pub fn get_batch(&mut self, id: &str) -> Result<Batch, Error> {
        self.fence()?;
        Batch::decode(self.run(Op::GetBatch, Some((id, &[])), self.options)?)
    }

    /// Commit a reservation before advancing one slice and publishing its checkpoint.
    ///
    /// # Errors
    /// Returns [`Error::Busy`] for a pending file request. Rejects a stopped job or failed commit.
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
    /// Returns [`Error::Busy`] for a pending file request. Never retries a lost commit.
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
        let structured = matches!(
            op,
            Op::CheckpointCell
                | Op::CheckpointBatch
                | Op::AcceptBatch
                | Op::AdvanceBatch
                | Op::SpawnPythonFiles
                | Op::AcceptPythonFile
                | Op::RecordPythonFile
        );
        if (!structured && payload.len() > 4096) || head.len() + payload.len() > MAX_HEAD as usize {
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
        native::recover(&mut self.buffer, op, head_len, input_len, limits)
    }
}
