//! Scoped fresh JavaScript. Dropping the owner closes its views. Dropping a run drops its tools.
use crate::{Call, Cell, Error, Event, ExecOptions, Language, Output, Status, Tool, native};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    future::{Future, poll_fn},
    ops::Deref,
    pin::{Pin, pin},
    sync::{Arc, Mutex, MutexGuard, PoisonError},
    task::{Poll, Waker},
};

/// Registered handlers become callable by guest code. Each enforces its own policy.
#[derive(Default)]
pub struct Program {
    /// Named host calls shared by fresh runs and sessions.
    pub tools: BTreeMap<String, Tool<'static>>,
    /// Additional ceilings for manual cells and sessions.
    pub limits: crate::Limits,
    /// Maximum room for new writes.
    pub storage_bytes: Option<u32>,
    /// Providers for manual cells and sessions only.
    #[cfg(feature = "web")]
    pub sandbox: crate::Sandbox,
}

/// Register the built-in interpreter and its host tool registry.
pub fn javascript(tools: BTreeMap<String, Tool<'static>>) -> Program {
    Program {
        tools,
        ..Program::default()
    }
}

/// Per-run ceilings. An omitted field inherits its parent ceiling.
#[derive(Default, Clone, Copy)]
pub struct Limits {
    /// Positive fuel units including setup. Defaults to ten billion. Manual cells and
    /// sessions need at least 20,000 and round down to multiples of 10,000.
    pub fuel: Option<u64>,
    /// Guest heap bytes, between 2 and 64 MiB to fit all three built-in images.
    pub memory_bytes: Option<u32>,
}

/// Configure shipped programs and their host tools.
#[derive(Default)]
pub struct Create {
    /// Explicit registrations replace defaults. Lite installs only these programs.
    pub programs: Vec<Program>,
    /// Initial ceilings.
    pub limits: Limits,
}

impl Create {
    /// Set the guest heap ceiling in bytes.
    #[must_use]
    pub const fn memory_bytes(mut self, bytes: u32) -> Self {
        self.limits.memory_bytes = Some(bytes);
        self
    }
}

/// Each omitted list inherits its parent. An empty list removes every name in that list.
#[derive(Default)]
pub struct Scope {
    /// Keep only these programs.
    pub programs: Option<Vec<String>>,
    /// Keep only these host tools.
    pub tools: Option<Vec<String>>,
    /// Lower resource ceilings.
    pub limits: Limits,
}

impl Scope {
    /// Keep only the named tools. An empty list denies all tools.
    #[must_use]
    pub fn tools(mut self, tools: Vec<String>) -> Self {
        self.tools = Some(tools);
        self
    }

    /// Lower the fuel ceiling for this view.
    #[must_use]
    pub const fn fuel(mut self, fuel: u64) -> Self {
        self.limits.fuel = Some(fuel);
        self
    }
}

/// Inputs for a fresh JavaScript module.
#[derive(Default)]
pub struct Exec<'a> {
    /// JavaScript source.
    pub source: &'a str,
    /// Keep only these programs for this invocation.
    pub programs: Option<Vec<String>>,
    /// Keep only these host tools for this invocation.
    pub tools: Option<Vec<String>>,
    /// Narrow resource ceilings for this invocation.
    pub limits: Limits,
    /// Completion interrupts slices and pending calls.
    pub cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
}

impl<'a> From<&'a str> for Exec<'a> {
    fn from(source: &'a str) -> Self {
        Self {
            source,
            ..Self::default()
        }
    }
}

impl<'a> Exec<'a> {
    /// Lower the fuel ceiling for this run.
    #[must_use]
    pub const fn fuel(mut self, fuel: u64) -> Self {
        self.limits.fuel = Some(fuel);
        self
    }

    /// Keep only the named tools. An empty list denies all tools.
    #[must_use]
    pub fn tools(mut self, tools: Vec<String>) -> Self {
        self.tools = Some(tools);
        self
    }

    /// Interrupt this run when the signal resolves.
    #[must_use]
    pub fn cancel(mut self, signal: impl Future<Output = ()> + Send + 'a) -> Self {
        self.cancel = Some(Box::pin(signal));
        self
    }
}

/// The resource that stopped the run.
#[derive(Debug, PartialEq, Eq)]
pub enum Limit {
    /// Instruction budget.
    Fuel,
    /// Guest heap.
    MemoryBytes,
    /// Concurrent pending calls.
    Operations,
    /// Report or aggregate output size.
    OutputBytes,
}

/// Cause of a failed run.
#[derive(Debug, PartialEq, Eq)]
pub enum Reason {
    /// Syntax error or uncaught guest exception.
    Guest,
    /// The guest requested a forbidden effect.
    PermissionDenied,
}

/// Terminal status after admission.
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    /// Caller cancellation or owner close.
    Cancelled,
    /// Normal completion with exit code zero.
    Exited(u8),
    /// Guest exception or denied effect.
    Failed(Reason),
    /// Resource exhaustion.
    Limited(Limit),
}

/// Owned terminal result.
#[derive(Debug, PartialEq)]
pub struct Receipt {
    /// Terminal status.
    pub status: Outcome,
    /// Text and image chunks in emission order.
    pub output: Vec<Output>,
}

/// Failure to admit or drive a run.
#[derive(Debug, PartialEq, Eq)]
pub enum HostError {
    /// Owner has closed.
    Closed,
    /// Missing or expanded permission.
    Denied,
    /// Zero, too small or expanded resource limit.
    Limit,
    /// Invalid registration.
    Unsupported,
    /// Underlying host failure.
    Driver(Error),
}

impl fmt::Display for HostError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for HostError {}

/// The effective grants of one immutable view.
#[derive(Debug, PartialEq, Eq)]
pub struct Capabilities {
    /// Allowed interpreters.
    pub languages: Vec<String>,
    /// Granted names in the host registry.
    pub host_tools: Vec<String>,
}

#[derive(Clone)]
struct Grants {
    capabilities: Arc<Capabilities>,
    fuel: u64,
    memory: u32,
}

impl Grants {
    fn allows_js(&self) -> bool {
        self.capabilities.languages.iter().any(|name| name == "js")
    }

    fn narrow(&self, options: Scope) -> Result<Self, HostError> {
        let mut child = self.clone();
        if options.programs.is_some() || options.tools.is_some() {
            let base = &self.capabilities;
            for (names, allowed) in [
                (options.programs.as_ref(), &base.languages),
                (options.tools.as_ref(), &base.host_tools),
            ] {
                let Some(names) = names else { continue };
                let mut seen = BTreeSet::new();
                if names
                    .iter()
                    .any(|name| name.is_empty() || !seen.insert(name))
                {
                    return Err(HostError::Unsupported);
                }
                if names.iter().any(|name| !allowed.contains(name)) {
                    return Err(HostError::Denied);
                }
            }
            child.capabilities = Arc::new(Capabilities {
                languages: options.programs.unwrap_or_else(|| base.languages.clone()),
                host_tools: options.tools.unwrap_or_else(|| base.host_tools.clone()),
            });
        }
        child.fuel = options.limits.fuel.unwrap_or(self.fuel);
        child.memory = options.limits.memory_bytes.unwrap_or(self.memory);
        if !(1..=self.fuel).contains(&child.fuel)
            || !(2 << 20..=self.memory).contains(&child.memory)
        {
            return Err(HostError::Limit);
        }
        Ok(child)
    }
}

#[derive(Default)]
struct Active {
    closed: bool,
    next: u64,
    waiting: BTreeMap<u64, Waker>,
}

pub(crate) struct Shared {
    pub(crate) tools: BTreeMap<String, Mutex<Tool<'static>>>,
    active: Mutex<Active>,
}

impl Shared {
    pub(crate) fn check(&self) -> Result<(), Error> {
        if self.lock().closed {
            return Err(Error::Closed);
        }
        Ok(())
    }

    pub(crate) async fn drive_session<T>(
        &self,
        work: impl Future<Output = Result<T, Error>>,
    ) -> Result<T, Error> {
        let mut registration = Registration::start(self).map_err(|error| match error {
            HostError::Limit => Error::Limit,
            _ => Error::Closed,
        })?;
        let mut future = pin!(work);
        poll_fn(|cx| {
            if registration.closed(cx.waker()) {
                return Poll::Ready(Err(Error::Canceled));
            }
            future.as_mut().poll(cx)
        })
        .await
    }

    fn lock(&self) -> MutexGuard<'_, Active> {
        self.active.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// Machine owner. Views share its tool registry and lifetime.
pub struct Os {
    /// The owner can also drive cells and persistent sessions.
    pub js: JavaScript,
}

/// The machine's JavaScript program. Views only borrow its isolated execution API.
pub struct JavaScript {
    view: View,
    pub(crate) limits: crate::Limits,
    pub(crate) storage_bytes: Option<u32>,
    #[cfg(feature = "web")]
    pub(crate) sandbox: crate::Sandbox,
}

impl Deref for JavaScript {
    type Target = Scoped;
    fn deref(&self) -> &Scoped {
        &self.view.js
    }
}

impl JavaScript {
    pub(crate) fn check(&self) -> Result<(), Error> {
        self.shared.check()?;
        if !self.grants.allows_js() {
            return Err(Error::CapabilityDenied);
        }
        if self.limits.max_checks == 0 {
            return Err(Error::Limit);
        }
        Ok(())
    }
}

impl Os {
    /// Start JavaScript with default ceilings and no host tools.
    ///
    /// # Errors
    /// Returns the admission error from [`Self::create`].
    pub fn new() -> Result<Self, HostError> {
        Self::create(Create::default())
    }

    /// Register a program with the default machine ceilings.
    ///
    /// # Errors
    /// Rejects empty tool names and invalid ceilings.
    pub fn with_program(program: Program) -> Result<Self, HostError> {
        Self::create(Create {
            programs: vec![program],
            limits: Limits::default(),
        })
    }

    /// Install shipped programs unless an explicit registration replaces the default.
    ///
    /// # Errors
    /// Rejects duplicate programs, empty tool names and invalid ceilings.
    pub fn create(options: Create) -> Result<Self, HostError> {
        Self::open(options, true)
    }

    /// Install only explicit programs. An empty machine cannot run cells.
    ///
    /// # Errors
    /// Rejects duplicate programs, empty tool names and invalid ceilings.
    pub fn create_lite(options: Create) -> Result<Self, HostError> {
        Self::open(options, false)
    }

    fn open(mut options: Create, include_defaults: bool) -> Result<Self, HostError> {
        if options.programs.len() > 1 {
            return Err(HostError::Unsupported);
        }
        let languages = if include_defaults || !options.programs.is_empty() {
            vec!["js".into()]
        } else {
            Vec::new()
        };
        let program = options.programs.pop().unwrap_or_default();
        let tools = program.tools;
        if tools.contains_key("") {
            return Err(HostError::Unsupported);
        }
        let grants = Grants {
            capabilities: Arc::new(Capabilities {
                languages,
                host_tools: tools.keys().cloned().collect(),
            }),
            fuel: 10_000_000_000,
            memory: 64 << 20,
        }
        .narrow(Scope {
            limits: options.limits,
            ..Scope::default()
        })?;
        let mut limits = program.limits;
        // Cell.budget adds an interval. A zero result cannot express a finite ceiling.
        let checks = (grants.fuel / 10_000).saturating_sub(1);
        limits.max_checks = if limits.max_checks == 0 {
            checks
        } else {
            limits.max_checks.min(checks)
        };
        limits.memory_bytes = limits.memory_bytes.min(u64::from(grants.memory));
        let shared = Arc::new(Shared {
            tools: tools
                .into_iter()
                .map(|(name, tool)| (name, Mutex::new(tool)))
                .collect(),
            active: Mutex::default(),
        });
        Ok(Self {
            js: JavaScript {
                view: View {
                    js: Scoped { shared, grants },
                },
                limits,
                storage_bytes: program.storage_bytes,
                #[cfg(feature = "web")]
                sandbox: program.sandbox,
            },
        })
    }

    /// Invalidate every view and wake all pending runs. No executor runs under the lock.
    pub fn close(&self) {
        let mut active = self.js.shared.lock();
        active.closed = true;
        let waiting = std::mem::take(&mut active.waiting);
        drop(active);
        for waker in waiting.into_values() {
            waker.wake();
        }
    }
}

impl Deref for Os {
    type Target = View;
    fn deref(&self) -> &View {
        &self.js.view
    }
}

impl Drop for Os {
    fn drop(&mut self) {
        self.close();
    }
}

/// A view can only narrow its own grants.
pub struct View {
    /// Scoped JavaScript interpreter.
    pub js: Scoped,
}

impl View {
    /// Inspect effective grants without borrowing any handlers.
    pub fn capabilities(&self) -> &Capabilities {
        &self.js.grants.capabilities
    }

    /// Derive a view without owner actions.
    ///
    /// # Errors
    /// Rejects closed owners and any expansion of authority or limits.
    pub fn scope(&self, options: Scope) -> Result<Self, HostError> {
        if self.js.shared.lock().closed {
            return Err(HostError::Closed);
        }
        Ok(Self {
            js: Scoped {
                shared: Arc::clone(&self.js.shared),
                grants: self.js.grants.narrow(options)?,
            },
        })
    }
}

/// Fresh cells share no guest globals, clock samples or random state.
pub struct Scoped {
    pub(crate) shared: Arc<Shared>,
    grants: Grants,
}

impl Scoped {
    /// Drive one module. Caller cancellation and close drop outstanding tool futures.
    ///
    /// # Errors
    /// Returns admission errors before dispatch and driver errors on host failure.
    pub async fn exec<'a>(&self, options: impl Into<Exec<'a>>) -> Result<Receipt, HostError> {
        let mut options = options.into();
        let mut registration = Registration::start(&self.shared)?;
        let grants = self.grants.narrow(Scope {
            programs: options.programs,
            tools: options.tools,
            limits: options.limits,
        })?;
        if !grants.allows_js() {
            return Err(HostError::Denied);
        }
        let mut future = pin!(self.execute(&grants, options.source));
        poll_fn(|cx| {
            if registration.closed(cx.waker())
                || options
                    .cancel
                    .as_mut()
                    .is_some_and(|c| c.as_mut().poll(cx).is_ready())
            {
                return Poll::Ready(Ok(Receipt {
                    status: Outcome::Cancelled,
                    output: vec![],
                }));
            }
            match future.as_mut().poll(cx) {
                Poll::Ready(Err(Error::ReportLimit)) => Poll::Ready(Ok(Receipt {
                    status: Outcome::Limited(Limit::OutputBytes),
                    output: vec![],
                })),
                other => other.map_err(HostError::Driver),
            }
        })
        .await
    }

    async fn execute(&self, grants: &Grants, source: &str) -> Result<Receipt, Error> {
        let mut handle = native::Handle::isolated(grants.memory, grants.fuel)?;
        let status = handle.spawn(
            source,
            Language::Js,
            r#"{"ordered":true,"room":0,"stored":[]}"#,
        )?;
        let mut cell = Cell::new(handle, None);
        cell.update(status)?;
        let mut run = Run {
            tools: &grants.capabilities.host_tools,
            stop: None,
        };
        let result = self
            .shared
            .drive(&mut cell, ExecOptions::<()>::default(), Some(&mut run))
            .await?;
        let status = if let Some(stop) = run.stop {
            stop
        } else if result.status == Status::Done {
            Outcome::Exited(0)
        } else {
            cell.handle
                .limit()?
                .map_or(Outcome::Failed(Reason::Guest), Outcome::Limited)
        };
        let output = if status == Outcome::Failed(Reason::PermissionDenied) {
            vec![]
        } else {
            result.output
        };
        Ok(Receipt { status, output })
    }
}

pub(crate) struct Run<'a> {
    tools: &'a [String],
    pub(crate) stop: Option<Outcome>,
}

impl Run<'_> {
    pub(crate) fn admit(&mut self, events: &[Event]) -> bool {
        for event in events {
            if let Event::Call(call) = event {
                if !matches!(call, Call::Tool { tool, .. } if self.tools.contains(tool)) {
                    self.stop = Some(Outcome::Failed(Reason::PermissionDenied));
                    return false;
                }
            }
        }
        true
    }
}

// A dropped future must not keep an executor task alive until owner close.
struct Registration<'a> {
    shared: &'a Shared,
    id: u64,
}

impl<'a> Registration<'a> {
    fn start(shared: &'a Shared) -> Result<Self, HostError> {
        let mut active = shared.lock();
        if active.closed {
            return Err(HostError::Closed);
        }
        active.next = active.next.checked_add(1).ok_or(HostError::Limit)?;
        Ok(Self {
            shared,
            id: active.next,
        })
    }

    fn closed(&mut self, waker: &Waker) -> bool {
        let mut active = self.shared.lock();
        if active.closed {
            return true;
        }
        if !active
            .waiting
            .get(&self.id)
            .is_some_and(|old| old.will_wake(waker))
        {
            active.waiting.insert(self.id, waker.clone());
        }
        false
    }
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        self.shared.lock().waiting.remove(&self.id);
    }
}
