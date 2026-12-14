//! Scoped commands, JavaScript, Python, shell, private files, live mounts and network access.
pub mod files;
pub mod jobs;
pub mod mount;
pub mod net;
pub mod python;
pub mod shell;
pub use crate::native::Store;
use crate::{
    Call, Cell, Error, Event, ExecOptions, Language, Output, Status, Tool, ToolError, Value, native,
};
pub use files::Permissions;
use std::{
    collections::{BTreeMap, BTreeSet},
    fmt,
    future::{Future, poll_fn},
    ops::Deref,
    pin::{Pin, pin},
    sync::{Arc, Mutex, MutexGuard, PoisonError, atomic::AtomicU32},
    task::{Poll, Waker},
};

/// Register each program once. Only JavaScript installs guest callbacks.
pub struct Program(ProgramKind);

type InstallFiles = fn(Arc<Shared>, Create, bool) -> Result<files::Files, HostError>;

enum ProgramKind {
    Command(String, jobs::Dispatch),
    JavaScript(Box<JavaScriptOptions>),
    Python,
    // Keep the volume constructor out of JavaScript-only binaries.
    Filesystem(InstallFiles),
    Shell {
        install: InstallFiles,
        utilities: fn() -> Result<Vec<String>, HostError>,
    },
}

/// Register the shell and its direct utilities. Utilities use a private volume even without [`fs`].
pub fn sh() -> Program {
    Program(ProgramKind::Shell {
        install: files::Files::install,
        utilities: jobs::utilities,
    })
}

/// Register a trusted command. Each poll must return promptly, without blocking the kernel.
pub fn command(
    name: impl Into<String>,
    run: impl Fn(jobs::Context<'_>) -> jobs::Action + Send + Sync + 'static,
) -> Program {
    Program(ProgramKind::Command(
        name.into(),
        jobs::Dispatch::Handler(Box::new(run)),
    ))
}

/// Register `curl`, `wget` or `git` for scoped network jobs. Other names fail installation.
pub fn network(name: impl Into<String>) -> Program {
    Program(ProgramKind::Command(name.into(), jobs::Dispatch::Network))
}

/// Register the private filesystem. Use [`Os::create_lite`] to omit JavaScript.
pub fn fs() -> Program {
    Program(ProgramKind::Filesystem(files::Files::install))
}

/// Register the embedded interpreter without granting access to files or tools.
pub fn python() -> Program {
    Program(ProgramKind::Python)
}

/// Registered handlers become callable by guest code. Each enforces its own policy.
#[derive(Default)]
pub struct JavaScriptOptions {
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

impl JavaScriptOptions {
    /// Register a handler for the call id and JSON input. A repeated name replaces its handler.
    /// Each call owns its future, so calls can overlap. Cancellation drops the future.
    #[must_use]
    pub fn tool<F>(
        mut self,
        name: impl Into<String>,
        mut handler: impl FnMut(u32, Value) -> F + Send + 'static,
    ) -> Self
    where
        F: Future<Output = Result<Value, ToolError>> + Send + 'static,
    {
        self.tools.insert(
            name.into(),
            Box::new(move |id, input| Box::pin(handler(id, input))),
        );
        self
    }
}

impl From<JavaScriptOptions> for Program {
    fn from(options: JavaScriptOptions) -> Self {
        Self(ProgramKind::JavaScript(Box::new(options)))
    }
}

/// Register the built-in interpreter and its host tool registry.
pub fn javascript(tools: BTreeMap<String, Tool<'static>>) -> Program {
    JavaScriptOptions {
        tools,
        ..JavaScriptOptions::default()
    }
    .into()
}

/// Per-run ceilings. An omitted field inherits its parent ceiling.
#[derive(Default, Clone, Copy)]
pub struct Limits {
    /// Positive fuel units including setup. Defaults to ten billion. Manual cells and
    /// sessions need at least 20,000 and round down to multiples of 10,000.
    pub fuel: Option<u64>,
    /// Memory ceiling in bytes. Views with JavaScript need at least 2 MiB.
    pub memory_bytes: Option<u32>,
    /// Bytes per pipe. Defaults to 4096 and must be positive.
    pub pipe_bytes: Option<u32>,
    /// Retained bytes per output stream. Defaults to 65536.
    pub output_bytes: Option<u32>,
    /// Total job I/O across descendants. Defaults to 64 MiB.
    pub io_bytes: Option<u64>,
    /// Job timer ceiling in milliseconds, from zero to the default of 86,400,000.
    pub timer_ms: Option<u32>,
    /// Absolute ceiling on fresh hops across the owner and its views. Defaults to 1024.
    pub network_requests: Option<u32>,
}

/// Configure shipped programs and freeze the machine's grants.
#[derive(Default)]
pub struct Create {
    /// One-hop transport and durable journal. No ambient transport.
    pub net: Option<Arc<dyn net::Host>>,
    /// Host-owned storage for private files and edit receipts.
    /// Stored machines require `fs` and support only optional JavaScript alongside it.
    pub store: Option<Store>,
    /// Machine name within the store. Defaults to `default` for stored owners.
    pub id: Option<String>,
    /// Explicit registrations replace matching defaults. Lite installs only these programs.
    pub programs: Vec<Program>,
    /// Seed absolute paths under /work in order. Duplicate paths fail creation.
    pub files: Vec<(String, Vec<u8>)>,
    /// Directory for relative paths. Defaults to /work.
    pub cwd: Option<String>,
    /// Private reads and writes by default. Explicit grants must list `/tmp` for job scratch.
    pub permissions: Option<files::Permissions>,
    /// Optional live worker for /w. Private permissions never grant mount access.
    pub mount: Option<mount::Mount>,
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
    /// Replace the clock, private roots and network hosts. Empty grants deny all three.
    pub permissions: Option<files::Permissions>,
    /// Restrict the live worker independently of private roots.
    pub mount: Option<mount::Grants>,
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
    /// Grant one `tools.fetch` attempt within ten seconds of run creation.
    /// Use a unique host identity of 1 to 240 printable ASCII bytes except `"` and `\`.
    pub network_id: Option<&'a str>,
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
    /// A live shell operation failed at the workspace worker or its guard.
    Mount(mount::Error),
    /// A command, file or parent directory does not exist.
    NotFound,
    /// Zero, too small or expanded resource limit.
    Limit,
    /// Malformed shell source.
    Syntax,
    /// Invalid registration or unsupported shell operation.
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
    /// Direct commands in registration order.
    pub commands: Vec<String>,
    /// Exact host grants and effective HTTP methods.
    pub net: net::Capabilities,
    /// Allowed interpreters.
    pub languages: Vec<String>,
    /// Granted names in the host registry.
    pub host_tools: Vec<String>,
}

#[derive(Clone)]
struct Grants {
    capabilities: Arc<Capabilities>,
    files: bool,
    shell_programs: Option<Arc<[String]>>,
    fuel: u64,
    memory: u32,
    jobs: JobLimits,
    network_requests: u32,
}

#[derive(Clone, Copy)]
pub(crate) struct JobLimits {
    pub clock: bool,
    pub timer_ms: u32,
    pub pipe: u32,
    pub output: u32,
    pub io: u32,
    pub read: bool,
    pub write: bool,
}

impl Default for JobLimits {
    fn default() -> Self {
        Self {
            clock: false,
            timer_ms: 86_400_000,
            pipe: 4096,
            output: 65536,
            io: 64 << 20,
            read: true,
            write: true,
        }
    }
}

impl JobLimits {
    // The job owns /tmp. The volume sees only the remaining roots, even for empty grants.
    fn restrict(
        &mut self,
        permissions: &mut Option<files::Permissions>,
        files: bool,
    ) -> Result<(), HostError> {
        let Some(roots) = permissions else {
            return Ok(());
        };
        for (paths, grant) in [
            (&mut roots.read, &mut self.read),
            (&mut roots.write, &mut self.write),
        ] {
            let requested = paths.iter().any(|path| path == "/tmp");
            if requested && !*grant {
                return Err(HostError::Denied);
            }
            *grant = requested;
            paths.retain(|path| path != "/tmp");
        }
        if !files && roots.read.is_empty() && roots.write.is_empty() {
            *permissions = None;
        }
        Ok(())
    }
}

impl Grants {
    fn allows(&self, language: &str) -> bool {
        self.capabilities.languages.iter().any(|p| p == language)
    }

    fn allows_shell_program(&self, name: &str) -> bool {
        self.allows("sh")
            && self.shell_programs.as_ref().map_or_else(
                || name == "sh" || native::shell_registered(name),
                |names| names.iter().any(|p| p == name),
            )
    }

    fn allows_program(&self, name: &str) -> bool {
        match name {
            "fs" => self.files,
            "js" | "py" | "sh" => self.allows(name),
            _ => {
                self.capabilities.commands.iter().any(|p| p == name)
                    || self.allows_shell_program(name)
            }
        }
    }

    fn initial(
        options: &mut Create,
        files: bool,
        capabilities: Capabilities,
    ) -> Result<Self, HostError> {
        let mut jobs = JobLimits {
            clock: options.permissions.as_ref().is_some_and(|p| p.clock),
            ..JobLimits::default()
        };
        let workspace = files || capabilities.languages.iter().any(|name| name == "sh");
        if !capabilities.commands.is_empty() {
            jobs.restrict(&mut options.permissions, workspace)?;
        }
        if !workspace
            && (!options.files.is_empty()
                || options.cwd.is_some()
                || options
                    .permissions
                    .as_ref()
                    .is_some_and(|p| !p.read.is_empty() || !p.write.is_empty()))
        {
            return Err(HostError::Unsupported);
        }
        Self {
            capabilities: Arc::new(capabilities),
            files,
            jobs,
            network_requests: options.limits.network_requests.unwrap_or(1024),
            shell_programs: None,
            fuel: 10_000_000_000,
            memory: 64 << 20,
        }
        .narrow(Scope {
            limits: options.limits,
            ..Scope::default()
        })
    }

    fn cell_limits(&self, mut limits: crate::Limits) -> crate::Limits {
        // Cell.budget adds an interval. A zero result cannot express a finite ceiling.
        let checks = (self.fuel / 10_000).saturating_sub(1);
        limits.max_checks = if limits.max_checks == 0 {
            checks
        } else {
            limits.max_checks.min(checks)
        };
        limits.memory_bytes = limits.memory_bytes.min(u64::from(self.memory));
        limits
    }

    fn narrow(&self, options: Scope) -> Result<Self, HostError> {
        let mut child = self.clone();
        if options.programs.is_some() || options.tools.is_some() {
            let base = &self.capabilities;
            for names in [&options.programs, &options.tools].into_iter().flatten() {
                let mut seen = BTreeSet::new();
                if names
                    .iter()
                    .any(|name| name.is_empty() || !seen.insert(name))
                {
                    return Err(HostError::Unsupported);
                }
            }
            let mut commands = base.commands.clone();
            let mut languages = base.languages.clone();
            if let Some(mut names) = options.programs {
                if names.iter().any(|name| !self.allows_program(name)) {
                    return Err(HostError::Denied);
                }
                child.files = names.iter().any(|p| p == "fs");
                commands.retain(|p| names.contains(p));
                languages.retain(|p| names.contains(p));
                names.retain(|p| self.allows_shell_program(p));
                child.shell_programs = Some(names.into());
            }
            if options
                .tools
                .iter()
                .flatten()
                .any(|name| !base.host_tools.contains(name))
            {
                return Err(HostError::Denied);
            }
            child.capabilities = Arc::new(Capabilities {
                commands,
                net: base.net.clone(),
                languages,
                host_tools: options.tools.unwrap_or_else(|| base.host_tools.clone()),
            });
        }
        if let Some(p) = options.permissions {
            if p.clock && !self.jobs.clock {
                return Err(HostError::Denied);
            }
            child.jobs.clock = p.clock;
            let caps = Arc::make_mut(&mut child.capabilities);
            let fetch = caps.net.methods.contains(&net::Method::Get);
            caps.net.narrow(p.net)?;
            if fetch && caps.net.hosts.is_empty() {
                caps.host_tools.retain(|tool| tool != "fetch");
            }
        }
        child.fuel = options.limits.fuel.unwrap_or(self.fuel);
        child.network_requests = options
            .limits
            .network_requests
            .unwrap_or(self.network_requests);
        child.memory = options.limits.memory_bytes.unwrap_or(self.memory);
        child.jobs.pipe = options.limits.pipe_bytes.unwrap_or(self.jobs.pipe);
        child.jobs.output = options.limits.output_bytes.unwrap_or(self.jobs.output);
        child.jobs.timer_ms = options.limits.timer_ms.unwrap_or(self.jobs.timer_ms);
        if let Some(io) = options.limits.io_bytes {
            child.jobs.io = u32::try_from(io).map_err(|_overflow| HostError::Limit)?;
        }
        if !(1..=self.fuel).contains(&child.fuel)
            || child.memory > self.memory
            || !(1..=self.jobs.pipe).contains(&child.jobs.pipe)
            || child.jobs.output > self.jobs.output
            || child.jobs.io > self.jobs.io
            || child.jobs.timer_ms > self.jobs.timer_ms
            || child.network_requests > self.network_requests
            || (child.memory < 2 << 20 && !child.capabilities.languages.is_empty())
        {
            return Err(HostError::Limit);
        }
        Ok(child)
    }
}

#[derive(Default)]
struct Active {
    closed: bool,
    volume: Option<native::Volume>,
    next: u64,
    waiting: BTreeMap<u64, Waker>,
}

pub(crate) struct Shared {
    commands: BTreeMap<String, jobs::Dispatch>,
    python_installed: bool,
    network_requests: AtomicU32,
    net: Option<Arc<dyn net::Host>>,
    pub(crate) tools: BTreeMap<String, Mutex<Tool<'static>>>,
    active: Mutex<Active>,
    closed: std::sync::Condvar,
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
        if !self.grants.allows("js") {
            return Err(Error::Denied);
        }
        if self.limits.max_checks == 0 {
            return Err(Error::Limit);
        }
        Ok(())
    }
}

impl Os {
    /// Start JavaScript and private files with default ceilings and no host tools.
    ///
    /// # Errors
    /// Returns the admission error from [`Self::create`].
    pub fn new() -> Result<Self, HostError> {
        Self::create(Create::default())
    }

    /// Grant one JavaScript tool with the default programs and ceilings.
    /// For several tools, chain [`JavaScriptOptions::tool`] and call [`Self::with_program`].
    ///
    /// # Errors
    /// Rejects an empty tool name.
    pub fn with_tool<F>(
        name: impl Into<String>,
        handler: impl FnMut(u32, Value) -> F + Send + 'static,
    ) -> Result<Self, HostError>
    where
        F: Future<Output = Result<Value, ToolError>> + Send + 'static,
    {
        Self::with_program(JavaScriptOptions::default().tool(name, handler))
    }

    /// Configure one program and keep the other defaults.
    ///
    /// # Errors
    /// Rejects empty tool names and invalid ceilings.
    pub fn with_program(program: impl Into<Program>) -> Result<Self, HostError> {
        Self::create(Create::default().programs(vec![program.into()]))
    }

    /// Install JavaScript and private files. Explicit registrations replace matching defaults.
    ///
    /// # Errors
    /// Rejects empty tool names and invalid ceilings.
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
    /// Rejects duplicate programs, invalid grants and file options without a private volume.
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
        let mut commands = BTreeMap::new();
        let mut names = Vec::new();
        let mut js = None;
        let mut py = false;
        let mut files = None;
        let mut shell = None;
        for Program(program) in std::mem::take(&mut options.programs) {
            match program {
                ProgramKind::Command(name, run) => {
                    if matches!(name.as_str(), "" | "js" | "fs" | "py" | "sh")
                        || (matches!(run, jobs::Dispatch::Network)
                            && !matches!(name.as_str(), "curl" | "wget" | "git"))
                        || commands.contains_key(&name)
                    {
                        return Err(HostError::Unsupported);
                    }
                    names.push(name.clone());
                    commands.insert(name, run);
                }
                ProgramKind::JavaScript(value) if js.is_none() => js = Some(value),
                ProgramKind::Python if !py => py = true,
                ProgramKind::Filesystem(install) if files.is_none() => files = Some(install),
                ProgramKind::Shell { install, utilities } if shell.is_none() => {
                    for name in utilities()? {
                        if commands
                            .insert(name.clone(), jobs::Dispatch::Utility)
                            .is_some()
                        {
                            return Err(HostError::Unsupported);
                        }
                        names.push(name);
                    }
                    shell = Some(install);
                }
                _ => return Err(HostError::Unsupported),
            }
        }
        if DEFAULTS {
            files.get_or_insert(files::Files::install);
        }
        // Only the private file grants participate in the authenticated storage binding.
        if id.is_some()
            && (files.is_none()
                || py
                || shell.is_some()
                || !commands.is_empty()
                || options.mount.is_some()
                || options.net.is_some()
                || options
                    .permissions
                    .as_ref()
                    .is_some_and(|p| !p.net.is_empty()))
        {
            return Err(HostError::Unsupported);
        }
        let mount = options.mount.take();
        if let Some(registration) = &mount {
            if files.is_none() {
                return Err(HostError::Unsupported);
            }
            registration.validate()?;
        }
        let mut languages = Vec::new();
        let has_js = DEFAULTS || js.is_some();
        if has_js {
            languages.push("js".into());
        }
        if py {
            languages.push("py".into());
        }
        if shell.is_some() {
            if commands.iter().any(|(name, command)| {
                !matches!(command, jobs::Dispatch::Utility) && native::shell_registered(name)
            }) {
                return Err(HostError::Unsupported);
            }
            languages.push("sh".into());
        }
        let program = js.unwrap_or_default();
        let tools = program.tools;
        if tools.contains_key("") || (options.net.is_some() && tools.contains_key("fetch")) {
            return Err(HostError::Unsupported);
        }
        let net = net::Capabilities::install(&options)?;
        let mut host_tools: Vec<_> = tools.keys().cloned().collect();
        if has_js && net.methods.contains(&net::Method::Get) {
            host_tools.push("fetch".into());
            host_tools.sort();
        }
        let grants = Grants::initial(
            &mut options,
            files.is_some(),
            Capabilities {
                commands: names,
                languages,
                net,
                host_tools,
            },
        )?;
        let limits = grants.cell_limits(program.limits);
        let shared = Arc::new(Shared {
            commands,
            python_installed: py,
            network_requests: AtomicU32::new(0),
            net: options.net.take(),
            tools: tools
                .into_iter()
                .map(|(name, tool)| (name, Mutex::new(tool)))
                .collect(),
            active: Mutex::default(),
            closed: std::sync::Condvar::new(),
        });
        let fs = match files.or(shell) {
            Some(install) => install(Arc::clone(&shared), options, restore)?,
            None => files::Files::disabled(Arc::clone(&shared)),
        };
        Ok(Self {
            id,
            js: JavaScript {
                view: View::new(fs, grants, mount.map(Arc::new)),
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
        let volume = active.volume.take();
        let waiting = std::mem::take(&mut active.waiting);
        drop(active);
        self.js.shared.closed.notify_all();
        drop(volume);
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
    /// Direct commands with this view's grants.
    pub command: jobs::Commands,
    /// Scoped HTTP operations over the owner's explicit transport.
    pub net: net::Net,
    /// Private files. Unregistered and disabled programs deny calls.
    pub fs: files::Files,
    /// Scoped JavaScript interpreter.
    pub js: Scoped,
    /// Scoped shell interpreter. Requires explicit [`sh`] registration.
    pub sh: shell::Shell,
    // Only the shell and explicit mount sessions receive the live worker.
    mount: Option<Arc<mount::Mount>>,
    owner: Arc<Shared>,
}

impl View {
    fn new(mut fs: files::Files, grants: Grants, mount: Option<Arc<mount::Mount>>) -> Self {
        fs.enabled &= grants.files;
        let js = Scoped {
            shared: Arc::clone(&fs.shared),
            access: fs.access.clone(),
            grants,
        };
        Self {
            command: jobs::Commands::new(&fs, &js.grants),
            net: net::Net::new(&js.shared, &js.grants),
            sh: shell::Shell::new(&js, &fs, mount.clone()),
            owner: Arc::clone(&js.shared),
            mount,
            fs,
            js,
        }
    }

    /// Borrow the Python program with this view's grants.
    pub fn py(&self) -> python::Python<'_> {
        python::Python(self)
    }

    /// Inspect effective grants without borrowing any handlers.
    pub fn capabilities(&self) -> &Capabilities {
        &self.js.grants.capabilities
    }

    fn check(&self) -> Result<(), HostError> {
        if self.js.shared.lock().closed {
            return Err(HostError::Closed);
        }
        // Public fields can move. Reject another owner or a sibling's wider file roots.
        if !Arc::ptr_eq(&self.owner, &self.js.shared)
            || !Arc::ptr_eq(&self.owner, &self.fs.shared)
            || self.js.grants.files != self.fs.enabled
            || self.js.access.as_ref().map(Arc::as_ptr) != self.fs.access.as_ref().map(Arc::as_ptr)
        {
            return Err(HostError::Denied);
        }
        Ok(())
    }

    /// Derive a view without owner actions.
    ///
    /// # Errors
    /// Rejects closed owners and any expansion of authority or limits.
    pub fn scope(&self, options: Scope) -> Result<Self, HostError> {
        self.check()?;
        let Scope {
            cwd,
            mut permissions,
            ..
        } = options;
        let mut grants = self.js.grants.narrow(Scope {
            programs: options.programs,
            tools: options.tools,
            limits: options.limits,
            permissions: permissions.clone(),
            ..Scope::default()
        })?;
        let mut mount = self.mount.clone().filter(|_| grants.files);
        if let Some(requested) = options.mount {
            let parent = mount.as_ref().ok_or(HostError::Denied)?;
            mount = Some(Arc::new(parent.narrow(requested)?));
        }
        if !self.js.shared.commands.is_empty() {
            grants
                .jobs
                .restrict(&mut permissions, self.fs.access.is_some())?;
        }
        Ok(Self::new(self.fs.scope(cwd, permissions)?, grants, mount))
    }
}

/// Fresh cells share no guest globals, clock samples or random state.
pub struct Scoped {
    pub(crate) shared: Arc<Shared>,
    access: Option<Arc<files::Access>>,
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
            ..Scope::default()
        })?;
        if !grants.allows("js") {
            return Err(HostError::Denied);
        }
        let mut future = pin!(self.execute(&grants, options.source, options.network_id));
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

    async fn execute(
        &self,
        grants: &Grants,
        source: &str,
        network_id: Option<&str>,
    ) -> Result<Receipt, Error> {
        let fetch = network_id
            .filter(|id| self.shared.net.is_some() && net::valid_id(id))
            .and_then(|id| {
                let deadline = net::after(std::time::Duration::from_secs(10)).ok()?;
                Some((net::Net::new(&self.shared, grants), id, deadline))
            });
        let mut handle = native::Handle::isolated(grants.memory, grants.fuel)?;
        let status = handle.spawn(
            source,
            Language::Js,
            r#"{"ordered":true,"room":0,"stored":[]}"#,
        )?;
        let mut cell = Cell::new(handle, None);
        cell.update(status)?;
        let mut run = Run {
            fetch,
            requires_id: self.shared.net.is_some(),
            tools: &grants.capabilities.host_tools,
            stop: None,
        };
        let result = self
            .shared
            .drive(
                &mut cell,
                ExecOptions::<()>::default(),
                Some(&mut run),
                None,
            )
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
    pub(crate) fetch: Option<(net::Net, &'a str, net::Deadline)>,
    requires_id: bool,
    tools: &'a [String],
    pub(crate) stop: Option<Outcome>,
}

impl Run<'_> {
    pub(crate) fn admit(&mut self, events: &[Event]) -> bool {
        for event in events {
            if let Event::Call(call) = event {
                if !matches!(call, Call::Tool { tool, .. } if self.tools.contains(tool)
                    && (tool != "fetch" || !self.requires_id || self.fetch.is_some()))
                {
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
