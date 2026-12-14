//! Direct commands use the kernel scheduler. Polls borrow a slot only until the handler returns.
use super::{Grants, HostError, Shared, files, net};
use crate::{Error, native};
use std::{
    io::Write,
    pin::pin,
    sync::Arc,
    task::{self, Poll, Waker},
    time::Duration,
};

pub(super) enum Dispatch {
    Handler(Box<dyn Fn(Context<'_>) -> Action + Send + Sync>),
    Network,
    Utility,
}

pub(super) fn utilities() -> Result<Vec<String>, HostError> {
    let mut job = native::Job::utilities()?;
    let mut reader = Reader(job.buffer());
    let mut names = Vec::new();
    for _ in 0..reader.word()? {
        names.push(reader.text()?.to_owned());
    }
    Ok(names)
}

/// Input ends after the supplied bytes. Arguments never pass through a shell.
#[derive(Clone, Copy, Default)]
pub struct Options<'a> {
    /// Registered name.
    pub name: &'a str,
    /// Literal arguments without the command name.
    pub args: &'a [&'a str],
    /// Initial input, empty by default.
    pub stdin: &'a [u8],
    /// Host identity for one network exchange. Use 1 to 240 printable ASCII bytes except `"` and `\`.
    pub network_id: Option<&'a str>,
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
    access: Option<Arc<files::Access>>,
    grants: Grants,
}

impl Commands {
    pub(super) fn new(fs: &files::Files, grants: &Grants) -> Self {
        Self {
            shared: Arc::clone(&fs.shared),
            access: fs.access.clone(),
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
        let dispatch = self
            .shared
            .commands
            .get(options.name)
            .ok_or(HostError::NotFound)?;
        let names = &self.grants.capabilities.commands;
        if !names.iter().any(|name| name == options.name) {
            return Err(HostError::Denied);
        }
        let exchange = options
            .network_id
            .filter(|id| !self.grants.capabilities.net.methods.is_empty() && net::valid_id(id))
            .and_then(|id| {
                let until = net::after(Duration::from_secs(10)).ok()?;
                Some((serde_json::to_string(&(id, "net")).ok()?, until))
            });
        if matches!(dispatch, Dispatch::Network) && exchange.is_none() {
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
                    writer.word(match self.shared.commands.get(name).ok_or(INVALID)? {
                        Dispatch::Handler(_) => 0,
                        Dispatch::Utility => 1,
                        Dispatch::Network => 4,
                    })?;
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
            exchange,
            handle: Some(handle),
            receipt: None,
        })
    }

    /// Spawn and wait synchronously. Network stages fail without a dispatch.
    ///
    /// # Errors
    /// Returns admission or bridge errors. Command failures return receipts.
    pub fn exec(&self, options: Options<'_>) -> Result<Receipt, HostError> {
        self.spawn(options)?.drive()
    }

    fn file(&self, mut request: files::Request<'_>) -> Result<Vec<u8>, HostError> {
        let mut active = self.shared.lock();
        if active.closed {
            return Err(HostError::Closed);
        }
        let access = self.access.as_deref().ok_or(HostError::Denied)?;
        let volume = active.volume.as_mut().ok_or(HostError::Denied)?;
        let mut reply = volume.call(access, request)?;
        // Create and overwrite form one operation under the volume lock.
        if request.op == 9 && reply.status == 1 {
            request.op = 10;
            reply = volume.call(access, request)?;
        }
        if reply.status != 0 {
            return Err(INVALID);
        }
        Ok(reply.data)
    }

    /// Spawn and wait with support for one scoped network exchange across all stages.
    ///
    /// # Errors
    /// Returns admission or bridge errors. Command failures return receipts.
    pub async fn exec_async(&self, options: Options<'_>) -> Result<Receipt, HostError> {
        self.spawn(options)?.drive_async(true).await
    }
}

/// One cooperative job. Wait and cancel borrow the same terminal receipt.
pub struct Job<'a> {
    commands: &'a Commands,
    exchange: Option<(String, net::Deadline)>,
    handle: Option<native::Job>,
    receipt: Option<Receipt>,
}

impl Job<'_> {
    /// Run synchronously. Network stages fail without a dispatch.
    ///
    /// # Errors
    /// Returns a driver error for malformed frames. Oversized actions fail the command.
    pub fn wait(&mut self) -> Result<&Receipt, HostError> {
        if self.receipt.is_none() {
            self.receipt = Some(self.drive()?);
        }
        self.receipt.as_ref().ok_or(INVALID)
    }

    /// Run with network support. Dropping a pending wait drops the job to prevent replay.
    ///
    /// # Errors
    /// Returns the same bridge errors as [`Self::wait`].
    pub async fn wait_async(&mut self) -> Result<&Receipt, HostError> {
        if self.receipt.is_none() {
            self.receipt = Some(self.drive_async(true).await?);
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
        // Synchronous waits block on owner close or expiry and never dispatch network work.
        match pin!(self.drive_async(false)).poll(&mut task::Context::from_waker(Waker::noop())) {
            Poll::Ready(result) => result,
            Poll::Pending => Err(INVALID),
        }
    }

    async fn drive_async(&mut self, asynchronous: bool) -> Result<Receipt, HostError> {
        // Never replay a poll if the callback unwinds or a reply fails to encode.
        let mut handle = self.handle.take().ok_or(INVALID)?;
        loop {
            if self.commands.shared.lock().closed {
                handle.cancel();
            }
            let len = match handle.next()? {
                native::Frame::Terminal(bytes) => return Reader(bytes).receipt(),
                native::Frame::Yield => continue,
                native::Frame::Timer(bytes) => {
                    let delay = Reader(bytes).word()?;
                    let shared = &self.commands.shared;
                    if timer(shared, delay, asynchronous).await? {
                        handle.wake();
                    } else {
                        handle.cancel();
                    }
                    continue;
                }
                native::Frame::File(bytes) => {
                    let mut reader = Reader(bytes);
                    let slot = reader.word()?;
                    let id = reader.word()?;
                    match self.commands.file(reader.request()?) {
                        Ok(data) => handle.complete(slot, id, 1, &data)?,
                        Err(HostError::NotFound) => handle.complete(slot, id, 2, &[])?,
                        Err(HostError::Denied | HostError::InvalidPath) => {
                            handle.complete(slot, id, 3, &[])?;
                        }
                        Err(HostError::Closed) => handle.cancel(),
                        Err(error) => return Err(error),
                    }
                    continue;
                }
                native::Frame::Poll(bytes, state) => {
                    let ctx = Reader(bytes).context(state)?;
                    let Some(Dispatch::Handler(run)) = self.commands.shared.commands.get(ctx.name)
                    else {
                        return Err(INVALID);
                    };
                    let action = run(ctx);
                    Writer::new(handle.buffer()).reply(&action)
                }
                native::Frame::Network(bytes) => {
                    let outcome = match self.exchange.take() {
                        Some((id, deadline)) if asynchronous => {
                            Reader(bytes).exchange(self.commands, &id, deadline).await?
                        }
                        _ => Err(net::Error::Denied),
                    };
                    Writer::new(handle.buffer()).network(outcome)
                }
            }
            .or_else(|_oversize| Writer::new(handle.buffer()).reply(&Action::Fail))?;
            handle.reply(len)?;
        }
    }
}

// Return false when owner close interrupts the wait. Bare Wasm never grants the clock.
async fn timer(shared: &Shared, delay: u32, asynchronous: bool) -> Result<bool, HostError> {
    if cfg!(all(target_arch = "wasm32", target_os = "unknown")) {
        return Err(HostError::Unsupported);
    }
    let duration = Duration::from_millis(u64::from(delay));
    if !asynchronous {
        let (active, _) = shared
            .closed
            .wait_timeout_while(shared.lock(), duration, |active| !active.closed)
            .unwrap_or_else(std::sync::PoisonError::into_inner);
        return Ok(!active.closed);
    }

    let due = std::time::Instant::now() + duration;
    let mut registration = match super::Registration::start(shared) {
        Ok(value) => value,
        Err(HostError::Closed) => return Ok(false),
        Err(error) => return Err(error),
    };
    let mut alarm = None;
    std::future::poll_fn(|cx| {
        if registration.closed(cx.waker()) {
            return Poll::Ready(Ok(false));
        }
        if std::time::Instant::now() >= due {
            return Poll::Ready(Ok(true));
        }
        // Dropping the sender interrupts the sleeper on cancellation or executor changes.
        if !matches!(&alarm, Some((waker, _)) if Waker::will_wake(waker, cx.waker())) {
            let sender = crate::run::alarm().map_err(|_| HostError::Driver(Error::Timer))?;
            sender
                .try_send((due, cx.waker().clone()))
                .map_err(|_| HostError::Driver(Error::Timer))?;
            alarm = Some((cx.waker().clone(), sender));
        }
        Poll::Pending
    })
    .await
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

    fn network(mut self, result: Result<net::Response, net::Error>) -> Result<u32, HostError> {
        match result {
            Ok(response) => {
                self.word(8)?;
                self.word(u32::from(response.reply.status))?;
                self.bytes(&response.reply.body)?;
            }
            Err(net::Error::Limit) => self.word(9)?,
            Err(net::Error::Uncertain) => self.word(10)?,
            Err(_) => self.word(1)?,
        }
        Ok(self.len)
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

    fn request(&mut self) -> Result<files::Request<'a>, HostError> {
        Ok(files::Request {
            // Only kernel requests carry rename, removal and listing. Handlers use FileKind.
            op: match self.word()? {
                0 => 2,
                1 => 9,
                2 => 4,
                3 => 19,
                4 => 20,
                5 => 25,
                _ => return Err(INVALID),
            },
            path: self.bytes()?,
            a: self.bytes()?,
            // One extra byte lets the kernel report a limit rather than return a prefix.
            end: 65537,
            ..files::Request::default()
        })
    }

    async fn exchange(
        mut self,
        commands: &Commands,
        id: &str,
        deadline: net::Deadline,
    ) -> Result<Result<net::Response, net::Error>, HostError> {
        let cap = self.word()?;
        let name = self.text()?;
        if !matches!(commands.shared.commands.get(name), Some(Dispatch::Network))
            || !commands
                .grants
                .capabilities
                .commands
                .iter()
                .any(|n| n == name)
        {
            return Err(INVALID);
        }
        let mut argv = vec![name.to_owned()];
        for _ in 0..self.word()? {
            argv.push(self.text()?.to_owned());
        }
        let options = net::Options {
            deadline: Some(deadline),
            max_request_bytes: cap,
            max_response_bytes: cap,
            ..net::Options::new(id)
        };
        let net = net::Net::new(&commands.shared, &commands.grants);
        Ok(net.command(&argv, self.bytes()?, options).await)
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
