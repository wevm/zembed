//! Scoped JavaScript and private files. Dropping the owner closes its views.
pub mod files;
pub use crate::native::Store;
use crate::{
    ActionError, Call, Cell, Error, Event, ExecOptions, Language, Output, Status, Value, native,
};
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    future::{Future, poll_fn},
    ops::Deref,
    pin::{Pin, pin},
    sync::{
        Arc, Mutex, MutexGuard, PoisonError,
        atomic::{AtomicBool, Ordering},
    },
    task::{Poll, Waker},
};

/// Register each program once. A custom program groups its actions under one grant.
pub struct Program(ProgramKind);

type Handler = Box<dyn Fn(Invocation, Value) -> crate::run::ActionFuture + Send + Sync>;

/// The caller's authority, without owner operations.
pub struct Invocation {
    /// Call identifier from the interpreter or native dispatcher.
    pub id: u32,
    /// A scoped view that expires when the handler returns or its future drops.
    pub sandbox: Arc<View>,
}

enum ProgramKind {
    Custom(String, Vec<(String, Handler)>),
    Invalid,
    JavaScript(Box<JavaScriptOptions>),
    // Keep the volume constructor out of JavaScript-only binaries.
    Filesystem(fn(Arc<Shared>, Create, bool) -> Result<files::Files, HostError>),
}

/// Register the private filesystem. Use [`Sandbox::create_lite`] to omit JavaScript.
pub fn fs() -> Program {
    Program(ProgramKind::Filesystem(files::Files::install))
}

/// Interpreter settings. Manual cells and sessions select their own language.
pub struct JavaScriptOptions {
    /// Accept TypeScript syntax in fresh runs. Defaults to true.
    pub typescript: bool,
    /// Additional ceilings for manual cells and sessions.
    pub limits: crate::Limits,
    /// Maximum room for new writes.
    pub storage_bytes: Option<u32>,
    /// Providers for manual cells and sessions only.
    #[cfg(feature = "web")]
    pub sandbox: crate::JavaScriptSandbox,
}

impl Default for JavaScriptOptions {
    fn default() -> Self {
        Self {
            typescript: true,
            limits: crate::Limits::default(),
            storage_bytes: None,
            #[cfg(feature = "web")]
            sandbox: crate::JavaScriptSandbox::default(),
        }
    }
}

/// Create a named program. Register at least one action before installation.
pub fn program(name: impl Into<String>) -> Program {
    Program(ProgramKind::Custom(name.into(), Vec::new()))
}

fn valid_name(name: &str) -> bool {
    // Match the guest proxy and the TypeScript program registry.
    !matches!(
        name,
        "" | "then"
            | "__proto__"
            | "constructor"
            | "toString"
            | "valueOf"
            | "hasOwnProperty"
            | "propertyIsEnumerable"
            | "isPrototypeOf"
            | "toLocaleString"
            | "__defineGetter__"
            | "__defineSetter__"
            | "__lookupGetter__"
            | "__lookupSetter__"
    ) && !name.starts_with(|c: char| c.is_ascii_digit())
        && name.bytes().all(|c| c.is_ascii_alphanumeric() || c == b'_')
}

impl Program {
    /// Register a custom action for the invocation and JSON input. Installation rejects
    /// duplicate names and attempts to extend a built-in program.
    /// Each call owns its future, so calls can overlap. Cancellation drops the future.
    #[must_use]
    pub fn action<F>(
        mut self,
        name: impl Into<String>,
        handler: impl Fn(Invocation, Value) -> F + Send + Sync + 'static,
    ) -> Self
    where
        F: Future<Output = Result<Value, ActionError>> + Send + 'static,
    {
        let ProgramKind::Custom(_, actions) = &mut self.0 else {
            return Self(ProgramKind::Invalid);
        };
        actions.push((
            name.into(),
            Box::new(move |context, input| Box::pin(handler(context, input))),
        ));
        self
    }
}

impl From<JavaScriptOptions> for Program {
    fn from(options: JavaScriptOptions) -> Self {
        Self(ProgramKind::JavaScript(Box::new(options)))
    }
}

/// Register the built-in interpreter with default settings.
pub fn javascript() -> Program {
    JavaScriptOptions::default().into()
}

/// Per-run ceilings. An omitted field inherits its parent ceiling.
#[derive(Default, Clone, Copy, Debug, PartialEq, Eq)]
pub struct Limits {
    /// Positive fuel units including setup. Defaults to ten billion. Manual cells and
    /// sessions need at least 20,000 and round down to multiples of 10,000.
    pub fuel: Option<u64>,
    /// Guest heap bytes, between 2 and 64 MiB to fit all three built-in images.
    pub memory_bytes: Option<u32>,
}

/// Configure shipped programs and freeze the machine's grants.
#[derive(Default)]
pub struct Create {
    /// Host-owned storage for private files and edit receipts.
    pub store: Option<Store>,
    /// Machine name within the store. Defaults to `default` for stored owners.
    pub id: Option<String>,
    /// Explicit registrations replace matching defaults. Lite installs only these programs.
    pub programs: Vec<Program>,
    /// Seed absolute paths under /work in order. Duplicate paths fail creation.
    pub files: Vec<(String, Vec<u8>)>,
    /// Directory for relative paths. Defaults to /work.
    pub cwd: Option<String>,
    /// Private reads and writes by default.
    pub permissions: Option<files::Permissions>,
    /// Initial ceilings.
    pub limits: Limits,
}

impl Create {
    /// Register the supplied programs.
    #[must_use]
    pub fn programs(mut self, programs: Vec<Program>) -> Self {
        self.programs = programs;
        self
    }

    /// Seed the private volume in order.
    #[must_use]
    pub fn files(mut self, files: Vec<(String, Vec<u8>)>) -> Self {
        self.files = files;
        self
    }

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
    /// Change the directory for relative paths.
    pub cwd: Option<String>,
    /// Restrict the private roots. Empty grants deny all file access.
    pub permissions: Option<files::Permissions>,
    /// Keep only these programs.
    pub programs: Option<Vec<String>>,
    /// Lower resource ceilings.
    pub limits: Limits,
}

impl Scope {
    /// Keep only the named programs. An empty list denies all programs.
    #[must_use]
    pub fn programs(mut self, programs: Vec<String>) -> Self {
        self.programs = Some(programs);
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
    /// JavaScript source with optional TypeScript syntax by default.
    pub source: &'a str,
    /// Keep only these programs for this invocation.
    pub programs: Option<Vec<String>>,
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

    /// Keep only the named programs, including `js` for this run.
    #[must_use]
    pub fn programs(mut self, programs: Vec<String>) -> Self {
        self.programs = Some(programs);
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
    /// A custom program rejected the invocation.
    Action(ActionError),
    /// Create found a stored machine under this name.
    AlreadyExists,
    /// A stored object failed authentication or validation.
    Corrupt,
    /// A request skipped a sequence number.
    Gap,
    /// The saved request names different inputs.
    Mismatch,
    /// The store no longer selects this owner.
    OwnershipLost,
    /// A subsequent request replaced this receipt.
    Retired,
    /// The store refused the operation.
    Storage,
    /// The driver cannot establish whether publication succeeded.
    Uncertain,
    /// Owner has closed.
    Closed,
    /// Missing or expanded permission.
    Denied,
    /// The name is not a canonical virtual path.
    InvalidPath,
    /// The window does not cover the required lines.
    InvalidRange,
    /// Invalid UTF-8 or an empty edit pattern.
    InvalidText,
    /// A file or parent directory does not exist.
    NotFound,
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
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Capabilities {
    /// Effective private directory, absent without the filesystem.
    pub cwd: Option<String>,
    /// Effective private roots, absent without the filesystem.
    pub permissions: Option<files::Permissions>,
    /// Effective ceilings, including inherited defaults.
    pub limits: Limits,
    /// Allowed interpreters.
    pub languages: Vec<String>,
    /// Granted custom programs.
    pub programs: Vec<String>,
}

#[derive(Clone)]
struct Grants {
    budget: Option<Arc<Budget>>,
    depth: u8,
    capabilities: Arc<Capabilities>,
    files: bool,
    fuel: u64,
    memory: u32,
}

impl Grants {
    fn narrow(&self, options: Scope) -> Result<Self, HostError> {
        let mut child = self.clone();
        if let Some(names) = options.programs {
            let mut seen = BTreeSet::new();
            if names
                .iter()
                .any(|name| name.is_empty() || !seen.insert(name.as_str()))
            {
                return Err(HostError::Unsupported);
            }
            let caps = Arc::make_mut(&mut child.capabilities);
            if names.iter().any(|name| match name.as_str() {
                "fs" => !self.files,
                "js" => caps.languages.is_empty(),
                _ => !caps.programs.contains(name),
            }) {
                return Err(HostError::Denied);
            }
            child.files = seen.contains("fs");
            caps.languages.retain(|p| seen.contains(p.as_str()));
            caps.programs.retain(|p| seen.contains(p.as_str()));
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

// A flat lineage keeps drops iterative and needs no owner registry of idle views.
#[derive(Clone, Default)]
struct Branch(Arc<[Arc<AtomicBool>]>);

impl Branch {
    fn child(&self) -> Self {
        let mut lineage = self.0.to_vec();
        lineage.push(Arc::default());
        Self(lineage.into())
    }

    fn revoked(&self) -> bool {
        self.0.iter().any(|flag| flag.load(Ordering::Acquire))
    }
}

#[derive(Default)]
struct Active {
    closed: bool,
    handlers: u32,
    volume: Option<native::Volume>,
    next: u64,
    waiting: BTreeMap<u64, (Branch, Waker)>,
}

pub(crate) struct Shared {
    actions: BTreeMap<String, Handler>,
    language: Language,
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
        let mut registration =
            Registration::start(self, &Branch::default()).map_err(|error| match error {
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

/// Sandbox owner. Views share its programs and lifetime.
pub struct Sandbox {
    /// The selected machine name, absent without a store.
    pub id: Option<String>,
    /// The owner can also drive cells and persistent sessions.
    pub js: JavaScript,
}

/// The machine's JavaScript program. Views only borrow its isolated execution API.
pub struct JavaScript {
    view: View,
    pub(crate) limits: crate::Limits,
    pub(crate) storage_bytes: Option<u32>,
    #[cfg(feature = "web")]
    pub(crate) sandbox: crate::JavaScriptSandbox,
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
        if self.grants.capabilities.languages.is_empty() {
            return Err(Error::Denied);
        }
        if self.limits.max_checks == 0 {
            return Err(Error::Limit);
        }
        Ok(())
    }
}

impl Sandbox {
    /// Start JavaScript and private files with default ceilings.
    ///
    /// # Errors
    /// Returns the admission error from [`Self::create`].
    pub fn new() -> Result<Self, HostError> {
        Self::create(Create::default())
    }

    /// Configure one program and keep the other defaults.
    ///
    /// # Errors
    /// Rejects invalid registrations and ceilings.
    pub fn with_program(program: impl Into<Program>) -> Result<Self, HostError> {
        Self::create(Create::default().programs(vec![program.into()]))
    }

    /// Install `js` and `fs`. Explicit registrations replace matching defaults.
    ///
    /// # Errors
    /// Rejects invalid registrations and ceilings.
    pub fn create(options: Create) -> Result<Self, HostError> {
        Self::install::<true>(options, false)
    }

    /// Claim private files and edit receipts. JavaScript starts fresh.
    /// # Errors
    /// Refuses missing, damaged or differently scoped machines.
    pub fn restore(options: Create) -> Result<Self, HostError> {
        Self::install::<true>(options, true)
    }

    /// Install only explicit programs. An empty list grants neither files nor JavaScript.
    ///
    /// # Errors
    /// Rejects duplicate programs, invalid grants and file options without a filesystem.
    pub fn create_lite(options: Create) -> Result<Self, HostError> {
        Self::install::<false>(options, false)
    }

    /// Claim a stored volume with explicit programs only.
    /// # Errors
    /// Requires a store, a filesystem and the original grants.
    pub fn restore_lite(options: Create) -> Result<Self, HostError> {
        Self::install::<false>(options, true)
    }

    fn install<const DEFAULTS: bool>(
        mut options: Create,
        restore: bool,
    ) -> Result<Self, HostError> {
        if (restore && !options.files.is_empty())
            || (options.store.is_none() && (restore || options.id.is_some()))
        {
            return Err(HostError::Unsupported);
        }
        let id = options
            .store
            .as_ref()
            .map(|_| options.id.get_or_insert_with(|| "default".into()).clone());
        let mut js = None;
        let mut files = None;
        let mut custom = Vec::new();
        let mut actions = BTreeMap::new();
        for Program(program) in std::mem::take(&mut options.programs) {
            match program {
                ProgramKind::Custom(name, handlers) => {
                    if !valid_name(&name)
                        || matches!(
                            name.as_str(),
                            "js" | "fs"
                                | "scope"
                                | "close"
                                | "capabilities"
                                | "id"
                                | "invoke"
                                | "revoke"
                        )
                        || handlers.is_empty()
                        || custom.contains(&name)
                    {
                        return Err(HostError::Unsupported);
                    }
                    for (action, handler) in handlers {
                        if !valid_name(&action)
                            || actions
                                .insert(format!("{name}.{action}"), handler)
                                .is_some()
                        {
                            return Err(HostError::Unsupported);
                        }
                    }
                    custom.push(name);
                }
                ProgramKind::JavaScript(value) if js.is_none() => js = Some(value),
                ProgramKind::Filesystem(install) if files.is_none() => files = Some(install),
                _ => return Err(HostError::Unsupported),
            }
        }
        if DEFAULTS {
            files.get_or_insert(files::Files::install);
        }
        if files.is_none()
            && (id.is_some()
                || !options.files.is_empty()
                || options.cwd.is_some()
                || options.permissions.is_some())
        {
            return Err(HostError::Unsupported);
        }
        let languages = if DEFAULTS || js.is_some() {
            vec!["js".into()]
        } else {
            vec![]
        };
        let program = js.unwrap_or_default();
        let grants = Grants {
            budget: None,
            depth: 0,
            capabilities: Arc::new(Capabilities {
                cwd: None,
                permissions: None,
                limits: Limits::default(),
                languages,
                programs: custom,
            }),
            files: files.is_some(),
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
            actions,
            language: if program.typescript {
                Language::Ts
            } else {
                Language::Js
            },
            active: Mutex::default(),
        });
        let fs = match files {
            Some(install) => install(Arc::clone(&shared), options, restore)?,
            None => files::Files::disabled(Arc::clone(&shared)),
        };
        Ok(Self {
            id,
            js: JavaScript {
                view: View::new(shared, fs, grants),
                limits,
                storage_bytes: program.storage_bytes,
                #[cfg(feature = "web")]
                sandbox: program.sandbox,
            },
        })
    }

    /// Invalidate every view and wake all pending runs. No executor runs under the lock.
    pub fn close(&self) {
        self.js.view.revoke();
    }
}

impl Deref for Sandbox {
    type Target = View;
    fn deref(&self) -> &View {
        &self.js.view
    }
}

impl Drop for Sandbox {
    fn drop(&mut self) {
        self.close();
    }
}

/// A view can only narrow its own grants.
pub struct View {
    /// Private files. Unregistered and disabled programs deny calls.
    pub fs: files::Files,
    /// Scoped JavaScript interpreter.
    pub js: Scoped,
}

impl View {
    fn new(shared: Arc<Shared>, fs: files::Files, mut grants: Grants) -> Self {
        let caps = Arc::make_mut(&mut grants.capabilities);
        caps.limits = Limits {
            fuel: Some(grants.fuel),
            memory_bytes: Some(grants.memory),
        };
        caps.cwd = fs.access.as_ref().map(|a| a.cwd.clone());
        caps.permissions = fs.access.as_ref().map(|a| files::Permissions {
            read: a.read.split_terminator('\0').map(str::to_owned).collect(),
            write: a.write.split_terminator('\0').map(str::to_owned).collect(),
        });
        Self {
            js: Scoped {
                shared,
                fs: fs.clone(),
                grants,
            },
            fs,
        }
    }

    /// Close this view and its descendants. Repeated calls have no effect.
    /// Revoking the root closes the owner. Only affected operations receive a wakeup.
    /// Active JavaScript runs return cancelled receipts. Pending native calls and new
    /// operations return [`HostError::Closed`].
    pub fn revoke(&self) {
        let mut active = self.js.shared.lock();
        let mut volume = None;
        if let Some(flag) = self.js.fs.branch.0.last() {
            if flag.swap(true, Ordering::AcqRel) {
                return;
            }
        } else {
            active.closed = true;
            volume = active.volume.take();
        }
        let closed = active.closed;
        let mut wake = Vec::new();
        active.waiting.retain(|_, (branch, waker)| {
            if closed || branch.revoked() {
                wake.push(std::mem::replace(waker, Waker::noop().clone()));
                return false;
            }
            true
        });
        drop(active);
        drop(volume);
        for waker in wake {
            waker.wake();
        }
    }

    /// Invoke a qualified action such as `market.price` with this view's grants.
    /// Nested actions share 256 calls, 16 levels and 64 MiB of JSON inputs and replies.
    /// The owner admits 256 simultaneous handlers until they settle or drop.
    ///
    /// # Errors
    /// Rejects missing programs, closed owners, exhausted budgets and failed actions.
    pub async fn invoke(&self, name: &str, input: Value) -> Result<Value, HostError> {
        self.check()?;
        let run = self.js.run(self.js.grants.clone(), false);
        if !run.allows(name) {
            return Err(HostError::Denied);
        }
        let id = run.reserve(&input)?;
        run.action(name, id, input).await
    }

    fn check(&self) -> Result<(), HostError> {
        if self.js.shared.lock().closed || self.js.fs.branch.revoked() {
            return Err(HostError::Closed);
        }
        Ok(())
    }

    /// Inspect effective grants without borrowing any handlers.
    pub fn capabilities(&self) -> &Capabilities {
        &self.js.grants.capabilities
    }

    /// Derive a view without owner actions.
    ///
    /// # Errors
    /// Rejects closed owners and any expansion of authority or limits.
    pub fn scope(&self, options: Scope) -> Result<Self, HostError> {
        self.check()?;
        let Scope {
            cwd, permissions, ..
        } = options;
        let grants = self.js.grants.narrow(Scope {
            programs: options.programs,
            limits: options.limits,
            ..Scope::default()
        })?;
        let mut fs = self.js.fs.scope(cwd, permissions, grants.files)?;
        fs.branch = self.js.fs.branch.child();
        Ok(Self::new(Arc::clone(&self.js.shared), fs, grants))
    }
}

/// Fresh cells share no guest globals, clock samples or random state.
pub struct Scoped {
    pub(crate) shared: Arc<Shared>,
    fs: files::Files,
    grants: Grants,
}

impl Scoped {
    /// Drive one module. Cancellation, revocation and close drop outstanding action futures
    /// and return [`Outcome::Cancelled`] without output once a run starts.
    ///
    /// # Errors
    /// Returns [`HostError::Closed`] if the view expires before admission.
    /// Returns other admission errors before dispatch and driver errors on host failure.
    pub async fn exec<'a>(&self, options: impl Into<Exec<'a>>) -> Result<Receipt, HostError> {
        let mut options = options.into();
        let mut registration = Registration::start(&self.shared, &self.fs.branch)?;
        let grants = self.grants.narrow(Scope {
            programs: options.programs,
            limits: options.limits,
            ..Scope::default()
        })?;
        if grants.capabilities.languages.is_empty() {
            return Err(HostError::Denied);
        }
        let mut future = pin!(self.execute(grants, options.source));
        poll_fn(|cx| {
            let cancelled = || {
                Poll::Ready(Ok(Receipt {
                    status: Outcome::Cancelled,
                    output: vec![],
                }))
            };
            if registration.closed(cx.waker())
                || options
                    .cancel
                    .as_mut()
                    .is_some_and(|c| c.as_mut().poll(cx).is_ready())
            {
                return cancelled();
            }
            let result = future.as_mut().poll(cx);
            if self.fs.branch.revoked() || self.shared.lock().closed {
                return cancelled();
            }
            match result {
                Poll::Ready(Err(Error::ReportLimit)) => Poll::Ready(Ok(Receipt {
                    status: Outcome::Limited(Limit::OutputBytes),
                    output: vec![],
                })),
                other => other.map_err(HostError::Driver),
            }
        })
        .await
    }

    pub(crate) fn session_run(&self, programs: Option<Vec<String>>) -> Result<Run, Error> {
        let grants = self
            .grants
            .narrow(Scope {
                programs,
                ..Scope::default()
            })
            .map_err(|_| Error::Denied)?;
        if grants.capabilities.languages.is_empty() {
            return Err(Error::Denied);
        }
        Ok(self.run(grants, true))
    }

    fn run(&self, mut grants: Grants, session: bool) -> Run {
        grants.depth += 1;
        let budget = grants.budget.get_or_insert_with(Arc::default).clone();
        let mut fs = self.fs.clone();
        if !grants.files {
            fs.access = None;
        }
        Run {
            view: Arc::new(View::new(Arc::clone(&self.shared), fs, grants)),
            session,
            budget,
            stop: None,
        }
    }

    async fn execute(&self, grants: Grants, source: &str) -> Result<Receipt, Error> {
        let mut handle = native::Handle::isolated(grants.memory, grants.fuel)?;
        let status = handle.spawn(
            source,
            self.shared.language,
            r#"{"ordered":true,"room":0,"stored":[]}"#,
        )?;
        let mut cell = Cell::new(handle, None);
        cell.update(status)?;
        let mut run = self.run(grants, false);
        let result = run
            .drive(&mut cell, ExecOptions::<()>::default(), None)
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

#[derive(Default)]
struct Budget(Mutex<Usage>);

#[derive(Default)]
struct Usage {
    calls: u32,
    bytes: u32,
}

impl Budget {
    fn charge(&self, bytes: u32, request: bool) -> Result<u32, HostError> {
        let mut used = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        if (request && used.calls == 256) || bytes > (64 << 20) - used.bytes {
            return Err(HostError::Limit);
        }
        used.calls += u32::from(request);
        used.bytes += bytes;
        Ok(used.calls)
    }

    fn length(value: &Value) -> Result<u32, HostError> {
        // Measure the wire length without allocating a second copy of the JSON.
        let mut bytes = Length(0);
        serde_json::to_writer(&mut bytes, value).map_err(|_| HostError::Limit)?;
        Ok(bytes.0)
    }
}

struct Length(u32);

impl std::io::Write for Length {
    fn write(&mut self, data: &[u8]) -> std::io::Result<usize> {
        let n = u32::try_from(data.len()).map_err(std::io::Error::other)?;
        self.0 = self
            .0
            .checked_add(n)
            .ok_or(std::io::ErrorKind::FileTooLarge)?;
        Ok(data.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

pub(crate) struct Run {
    view: Arc<View>,
    session: bool,
    budget: Arc<Budget>,
    pub(crate) stop: Option<Outcome>,
}

impl Run {
    fn allows(&self, name: &str) -> bool {
        if matches!(name, "fs.readText" | "fs.writeText") {
            return self.view.js.grants.files;
        }
        name.split_once('.').is_some_and(|(program, _)| {
            self.view
                .capabilities()
                .programs
                .iter()
                .any(|p| p == program)
                && self.view.js.shared.actions.contains_key(name)
        })
    }

    fn reserve(&self, input: &Value) -> Result<u32, HostError> {
        if self.view.js.grants.depth > 16 {
            return Err(HostError::Limit);
        }
        self.budget.charge(Budget::length(input)?, true)
    }

    pub(crate) fn admit(&mut self, events: &[Event]) -> bool {
        for event in events {
            if let Event::Call(call) = event {
                if let Call::Tool { tool, input, .. } = call {
                    if self.allows(tool) {
                        if self.reserve(input).is_err() {
                            self.stop = Some(Outcome::Limited(Limit::Operations));
                            return false;
                        }
                        continue;
                    }
                }
                if !self.session {
                    self.stop = Some(Outcome::Failed(Reason::PermissionDenied));
                    return false;
                }
            }
        }
        true
    }

    pub(crate) fn dispatch(&self, name: &str, id: u32, input: &Value) -> crate::run::ActionFuture {
        if !self.allows(name) {
            let message = format!("Unknown tool: {name}");
            return Box::pin(std::future::ready(Err(message.into())));
        }
        let action = self.action(name, id, input.clone());
        Box::pin(async move {
            action.await.map_err(|error| match error {
                HostError::Action(reason) => reason,
                HostError::Limit => "limit".into(),
                other => other.to_string().into(),
            })
        })
    }

    fn action(
        &self,
        name: &str,
        id: u32,
        input: Value,
    ) -> impl Future<Output = Result<Value, HostError>> + Send + use<> {
        let budget = Arc::clone(&self.budget);
        let view = Arc::clone(&self.view);
        let name = name.to_owned();
        async move {
            let value = if let Some(handler) = view.js.shared.actions.get(&name) {
                match Pending::call(&view, handler, id, input).await? {
                    Ok(value) => value,
                    Err(reason) => {
                        budget.charge(
                            u32::try_from(reason.0.len()).map_err(|_| HostError::Limit)?,
                            false,
                        )?;
                        return Err(HostError::Action(reason));
                    }
                }
            } else {
                Self::builtin(&view, &name, &input)?
            };
            budget.charge(Budget::length(&value)?, false)?;
            Ok(value)
        }
    }

    fn builtin(view: &View, name: &str, input: &Value) -> Result<Value, HostError> {
        let field = |key: &str| {
            input
                .get(key)
                .and_then(Value::as_str)
                .ok_or(HostError::Unsupported)
        };
        match name {
            "fs.readText" => {
                let result = view.fs.read_text(field("path")?, None)?;
                Ok(crate::json!({"text":result.text, "truncated":result.truncated}))
            }
            "fs.writeText" => {
                let target = files::Target::Path(field("path")?);
                match view.fs.write_text(target, field("text")?)? {
                    files::Commit::Committed { .. } => Ok(crate::json!({"status":"committed"})),
                    files::Commit::Conflict => Ok(crate::json!({"status":"conflict"})),
                    _ => Err(HostError::Unsupported),
                }
            }
            _ => Err(HostError::Unsupported),
        }
    }
}

// Expire the invocation before dropping user code. Release its slot only after that drop.
struct Pending<'a> {
    view: Arc<View>,
    future: Option<crate::run::ActionFuture>,
    _slot: Slot<'a>,
}

struct Slot<'a>(&'a Shared);

impl Drop for Slot<'_> {
    fn drop(&mut self) {
        self.0.lock().handlers -= 1;
    }
}

impl Drop for Pending<'_> {
    fn drop(&mut self) {
        self.view.revoke();
    }
}

impl Pending<'_> {
    async fn call(
        view: &View,
        handler: &Handler,
        id: u32,
        input: Value,
    ) -> Result<Result<Value, ActionError>, HostError> {
        let child = Arc::new(view.scope(Scope::default())?);
        let shared = &view.js.shared;
        let slot = {
            let mut active = shared.lock();
            if active.closed || child.js.fs.branch.revoked() {
                return Err(HostError::Closed);
            }
            if active.handlers == 256 {
                return Err(HostError::Limit);
            }
            active.handlers += 1;
            Slot(shared)
        };
        let mut pending = Pending {
            view: child,
            future: None,
            _slot: slot,
        };
        let mut registration = Registration::start(shared, &pending.view.js.fs.branch)?;
        pending.future = Some(handler(
            Invocation {
                id,
                sandbox: Arc::clone(&pending.view),
            },
            input,
        ));
        let future = pending.future.as_mut().ok_or(HostError::Unsupported)?;
        poll_fn(|cx| {
            if registration.closed(cx.waker()) {
                return Poll::Ready(Err(HostError::Closed));
            }
            let result = future.as_mut().poll(cx);
            pending.view.check()?;
            result.map(Ok)
        })
        .await
    }
}

// A dropped future must not keep an executor task alive until owner close.
struct Registration<'a> {
    shared: &'a Shared,
    branch: Branch,
    id: u64,
}

impl<'a> Registration<'a> {
    fn start(shared: &'a Shared, branch: &Branch) -> Result<Self, HostError> {
        let mut active = shared.lock();
        if active.closed || branch.revoked() {
            return Err(HostError::Closed);
        }
        active.next = active.next.checked_add(1).ok_or(HostError::Limit)?;
        Ok(Self {
            shared,
            branch: branch.clone(),
            id: active.next,
        })
    }

    fn closed(&mut self, waker: &Waker) -> bool {
        let next = waker.clone();
        let mut active = self.shared.lock();
        if active.closed || self.branch.revoked() {
            return true;
        }
        if !active
            .waiting
            .get(&self.id)
            .is_some_and(|(_, old)| old.will_wake(waker))
        {
            let old = active.waiting.insert(self.id, (self.branch.clone(), next));
            drop(active);
            drop(old);
        }
        false
    }
}

impl Drop for Registration<'_> {
    fn drop(&mut self) {
        let removed = self.shared.lock().waiting.remove(&self.id);
        drop(removed);
    }
}
