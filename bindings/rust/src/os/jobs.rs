//! Direct commands use the kernel scheduler. Polls borrow a slot only until the handler returns.
use super::{Grants, HostError, Shared};
use crate::{Error, native};
use std::{io::Write, sync::Arc};

pub(super) type Handler = Box<dyn Fn(Context<'_>) -> Action + Send + Sync>;

/// Input ends after the supplied bytes. Arguments never pass through a shell.
#[derive(Clone, Copy, Default)]
pub struct Options<'a> {
    /// Registered name.
    pub name: &'a str,
    /// Literal arguments without the command name.
    pub args: &'a [&'a str],
    /// Initial input, empty by default.
    pub stdin: &'a [u8],
}

/// A pipeline stage reads from its inherited input.
#[derive(Default)]
pub struct Invocation {
    /// Registered name.
    pub name: String,
    /// Literal arguments.
    pub args: Vec<String>,
}

/// One synchronous scheduler response from a trusted handler.
pub enum Action {
    /// Return control without requesting I/O.
    Yield,
    /// Stop with a command failure.
    Fail,
    /// Exit with this code.
    Exit(u8),
    /// Read up to this many bytes.
    Read(u32),
    /// Offer bytes to standard output.
    Stdout(Vec<u8>),
    /// Offer diagnostic bytes.
    Stderr(Vec<u8>),
    /// Run these stages under the same grants and budget.
    Pipeline(Vec<Invocation>),
    /// Access a job-private file at `/tmp/simple-name`.
    File {
        /// Strictly increasing request number for this process.
        id: u32,
        /// Read, replace or append bytes.
        kind: FileKind,
        /// Absolute scratch path.
        path: String,
        /// Write or append payload. Empty for reads.
        data: Vec<u8>,
    },
}

/// Operations on the current job's scratch space.
pub enum FileKind {
    /// Read a whole file.
    Read,
    /// Create or replace a file.
    Write,
    /// Create a file or append to its contents.
    Append,
}

/// The kernel reports the previous file operation on the next poll.
#[derive(Debug, PartialEq, Eq)]
pub enum Reply<'a> {
    /// Read contents or an empty slice for writes.
    Ok(&'a [u8]),
    /// No file exists at that name.
    Missing,
    /// The path or grant forbids the operation.
    Denied,
    /// The outcome remains unknown.
    Uncertain,
}

/// The current command and its previous completion. No host resources accompany a poll.
pub struct Context<'a> {
    /// Registered name.
    pub name: &'a str,
    /// Literal arguments without the command name.
    pub args: Vec<&'a str>,
    /// First poll of this process.
    pub initial: bool,
    /// Bytes from the last read.
    pub input: &'a [u8],
    /// Bytes transferred. A write may accept only a prefix.
    pub count: u32,
    /// Pipeline exit code.
    pub code: u8,
    /// No more input remains.
    pub eof: bool,
    /// The pipe has no reader.
    pub broken: bool,
    /// File completion, absent after other actions.
    pub reply: Option<Reply<'a>>,
    /// Private 65,536-byte continuation for this slot.
    pub state: &'a mut [u8],
}

/// Only a normal exit carries a code.
#[derive(Debug, PartialEq, Eq)]
pub enum Status {
    /// Normal completion, including nonzero exit codes.
    Exited(u8),
    /// A command failed.
    Failed,
    /// The job exhausted a resource.
    Limited,
    /// The caller or owner stopped the job.
    Cancelled,
    /// The kernel could not confirm the outcome.
    Uncertain,
}

/// Owned terminal output for the whole job.
#[derive(Debug, PartialEq, Eq)]
pub struct Receipt {
    /// Terminal disposition.
    pub status: Status,
    /// Standard output bytes.
    pub stdout: Vec<u8>,
    /// Diagnostic bytes.
    pub stderr: Vec<u8>,
    /// Captured output exceeded the retention limit.
    pub truncated: bool,
    /// Fuel consumed across all stages.
    pub fuel: u64,
}

/// A view's direct command registry.
pub struct Commands {
    shared: Arc<Shared>,
    grants: Grants,
}

impl Commands {
    pub(super) fn new(shared: &Arc<Shared>, grants: &Grants) -> Self {
        Self {
            shared: Arc::clone(shared),
            grants: grants.clone(),
        }
    }

    /// Admit a command without invoking any handlers.
    ///
    /// # Errors
    /// Rejects closed owners, unknown or denied commands, invalid input and exhausted limits.
    pub fn spawn(&self, options: Options<'_>) -> Result<Job<'_>, HostError> {
        if self.shared.lock().closed {
            return Err(HostError::Closed);
        }
        if options.name.is_empty() {
            return Err(HostError::Unsupported);
        }
        if !self.shared.commands.contains_key(options.name) {
            return Err(HostError::NotFound);
        }
        let names = &self.grants.capabilities.commands;
        if !names.iter().any(|name| name == options.name) {
            return Err(HostError::Denied);
        }
        let handle = native::Job::start(
            self.grants.fuel,
            self.grants.memory,
            self.grants.jobs,
            |buf| {
                let mut writer = Writer::new(buf);
                writer.word(u32::try_from(names.len()).map_err(|_overflow| HostError::Limit)?)?;
                for name in names {
                    writer.word(0)?;
                    writer.bytes(name.as_bytes())?;
                }
                writer.bytes(options.name.as_bytes())?;
                writer.strings(options.args)?;
                writer.bytes(options.stdin)?;
                Ok(writer.len)
            },
        )?;
        Ok(Job {
            commands: self,
            handle: Some(handle),
            receipt: None,
        })
    }

    /// Spawn and wait synchronously.
    ///
    /// # Errors
    /// Returns admission or bridge errors. Command failures return receipts.
    pub fn exec(&self, options: Options<'_>) -> Result<Receipt, HostError> {
        self.spawn(options)?.drive()
    }
}

/// One cooperative job. Wait and cancel borrow the same terminal receipt.
pub struct Job<'a> {
    commands: &'a Commands,
    handle: Option<native::Job>,
    receipt: Option<Receipt>,
}

impl Job<'_> {
    /// Run the job until completion. Owner close requests cancellation between polls.
    ///
    /// # Errors
    /// Returns a driver error for malformed frames. Oversized actions fail the command.
    pub fn wait(&mut self) -> Result<&Receipt, HostError> {
        if self.receipt.is_none() {
            self.receipt = Some(self.drive()?);
        }
        self.receipt.as_ref().ok_or(INVALID)
    }

    /// Cancel this job and its descendants unless it already finished.
    ///
    /// # Errors
    /// Returns the same bridge errors as [`Self::wait`].
    pub fn cancel(&mut self) -> Result<&Receipt, HostError> {
        if let Some(handle) = &mut self.handle {
            handle.cancel();
        }
        self.wait()
    }

    fn drive(&mut self) -> Result<Receipt, HostError> {
        // Never replay a poll if the callback unwinds or a reply fails to encode.
        let mut handle = self.handle.take().ok_or(INVALID)?;
        loop {
            if self.commands.shared.lock().closed {
                handle.cancel();
            }
            let action = match handle.next()? {
                native::Frame::Terminal(bytes) => return Reader(bytes).receipt(),
                native::Frame::File(bytes) => {
                    // The kernel serves scratch itself. Direct commands have no other file grant.
                    let mut reader = Reader(bytes);
                    let slot = reader.word()?;
                    let id = reader.word()?;
                    handle.deny_file(slot, id)?;
                    continue;
                }
                native::Frame::Poll(bytes, state) => {
                    let ctx = Reader(bytes).context(state)?;
                    let run = self.commands.shared.commands.get(ctx.name).ok_or(INVALID)?;
                    run(ctx)
                }
            };
            let len = Writer::new(handle.buffer())
                .reply(&action)
                .or_else(|_oversize| Writer::new(handle.buffer()).reply(&Action::Fail))?;
            handle.reply(len)?;
        }
    }
}

struct Writer<'a> {
    bytes: &'a mut [u8],
    len: u32,
}

impl<'a> Writer<'a> {
    fn new(bytes: &'a mut [u8]) -> Self {
        Self { bytes, len: 0 }
    }

    fn put(&mut self, bytes: &[u8]) -> Result<(), HostError> {
        self.bytes
            .write_all(bytes)
            .map_err(|_full| HostError::Limit)?;
        self.len += u32::try_from(bytes.len()).map_err(|_overflow| HostError::Limit)?;
        Ok(())
    }

    fn word(&mut self, value: u32) -> Result<(), HostError> {
        self.put(&value.to_le_bytes())
    }

    fn bytes(&mut self, bytes: &[u8]) -> Result<(), HostError> {
        self.word(u32::try_from(bytes.len()).map_err(|_overflow| HostError::Limit)?)?;
        self.put(bytes)
    }

    fn strings(&mut self, list: &[impl AsRef<str>]) -> Result<(), HostError> {
        self.word(u32::try_from(list.len()).map_err(|_overflow| HostError::Limit)?)?;
        for text in list {
            self.bytes(text.as_ref().as_bytes())?;
        }
        Ok(())
    }

    fn reply(mut self, action: &Action) -> Result<u32, HostError> {
        match action {
            Action::Yield => self.word(0)?,
            Action::Fail => self.word(1)?,
            Action::Exit(code) => {
                self.word(2)?;
                self.word(u32::from(*code))?;
            }
            Action::Read(size) => {
                self.word(3)?;
                self.word(*size)?;
            }
            Action::Stdout(bytes) | Action::Stderr(bytes) => {
                self.word(if matches!(action, Action::Stdout(_)) {
                    4
                } else {
                    5
                })?;
                self.bytes(bytes)?;
            }
            Action::Pipeline(stages) => {
                self.word(6)?;
                self.word(u32::try_from(stages.len()).map_err(|_overflow| HostError::Limit)?)?;
                for stage in stages {
                    self.bytes(stage.name.as_bytes())?;
                    self.strings(&stage.args)?;
                }
            }
            Action::File {
                id,
                kind,
                path,
                data,
            } => {
                self.word(7)?;
                self.word(*id)?;
                self.word(match kind {
                    FileKind::Read => 0,
                    FileKind::Write => 1,
                    FileKind::Append => 2,
                })?;
                self.bytes(path.as_bytes())?;
                self.bytes(data)?;
            }
        }
        Ok(self.len)
    }
}

const INVALID: HostError = HostError::Driver(Error::InvalidReport);
struct Reader<'a>(&'a [u8]);

impl<'a> Reader<'a> {
    fn word(&mut self) -> Result<u32, HostError> {
        let (bytes, rest) = self.0.split_first_chunk().ok_or(INVALID)?;
        self.0 = rest;
        Ok(u32::from_le_bytes(*bytes))
    }

    fn bytes(&mut self) -> Result<&'a [u8], HostError> {
        let len = self.word()?;
        let (bytes, rest) = self.0.split_at_checked(len as usize).ok_or(INVALID)?;
        self.0 = rest;
        Ok(bytes)
    }

    fn text(&mut self) -> Result<&'a str, HostError> {
        std::str::from_utf8(self.bytes()?).map_err(|_utf8| INVALID)
    }

    fn context(mut self, state: &'a mut [u8]) -> Result<Context<'a>, HostError> {
        // The kernel selects the state slot before lending its bytes.
        let _slot = self.word()?;
        let initial = self.word()? != 0;
        let count = self.word()?;
        let code = u8::try_from(self.word()?).map_err(|_overflow| INVALID)?;
        let eof = self.word()? != 0;
        let broken = self.word()? != 0;
        let name = self.text()?;
        let mut args = Vec::new();
        for _ in 0..self.word()? {
            args.push(self.text()?);
        }
        Ok(Context {
            name,
            args,
            initial,
            count,
            code,
            eof,
            broken,
            input: self.bytes()?,
            reply: match self.word()? {
                0 => None,
                1 => Some(Reply::Ok(self.bytes()?)),
                2 => Some(Reply::Missing),
                3 => Some(Reply::Denied),
                4 => Some(Reply::Uncertain),
                _ => return Err(INVALID),
            },
            state,
        })
    }

    fn receipt(mut self) -> Result<Receipt, HostError> {
        let status = self.word()?;
        let code = self.word()?;
        let truncated = self.word()? != 0;
        let (bytes, rest) = self.0.split_first_chunk().ok_or(INVALID)?;
        self.0 = rest;
        let fuel = f64::from_le_bytes(*bytes);
        if !(0.0..=10_000_000_000.0).contains(&fuel) || fuel.fract() != 0.0 {
            return Err(INVALID);
        }
        #[expect(
            clippy::cast_possible_truncation,
            clippy::cast_sign_loss,
            reason = "The bridge represents nonnegative whole fuel units as doubles."
        )]
        let fuel = fuel as u64;
        Ok(Receipt {
            status: match status {
                0 => Status::Exited(u8::try_from(code).map_err(|_overflow| INVALID)?),
                1 => Status::Failed,
                2 => Status::Limited,
                3 => Status::Cancelled,
                4 => Status::Uncertain,
                _ => return Err(INVALID),
            },
            stdout: self.bytes()?.to_vec(),
            stderr: self.bytes()?.to_vec(),
            truncated,
            fuel,
        })
    }
}
