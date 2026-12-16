//! Scoped JavaScript and private files. Dropping the owner closes its views.
pub mod files;
pub use crate::native::Store;
use crate::{
    ActionError, Call, Cell, Error, ExecOptions, Language, Output, Run, RunError, Value, native,
};
use serde::de::DeserializeOwned;
use serde_json::value::RawValue;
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

/// Register each tool once. A custom tool groups its actions under one grant.
pub struct Tool(ToolKind);

type Handler = Box<dyn Fn(Invocation, Value) -> crate::run::ActionFuture + Send + Sync>;

/// The caller's authority, without owner operations.
pub struct Invocation {
    /// Call identifier from the interpreter or native dispatcher.
    pub id: u32,
    /// A scoped view that expires when the handler returns or its future drops.
    pub sandbox: Arc<View>,
}

/// A synchronous action takes only its input and returns at once.
pub(crate) type SyncHandler = Arc<dyn Fn(Value) -> Result<Value, ActionError> + Send + Sync>;
/// Granted synchronous actions by tool and action name.
pub(crate) type SyncTools = BTreeMap<String, BTreeMap<String, SyncHandler>>;

/// An action's name, description and input schema, which [`View::declarations`] renders.
#[derive(Clone, Default, serde::Serialize)]
struct Declared {
    name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    description: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    schema: Option<String>,
}

/// A custom tool's declared actions in registration order.
#[derive(serde::Serialize)]
struct DeclaredTool {
    name: String,
    sync: bool,
    actions: Vec<Declared>,
}

enum ToolKind {
    Custom(
        String,
        Vec<(String, Handler)>,
        Vec<(String, SyncHandler)>,
        Vec<Declared>,
    ),
    Invalid,
    JavaScript(Box<JavaScriptOptions>),
    Network(crate::net::Transport),
    Shell,
    // Keep the volume constructor out of JavaScript-only binaries.
    Filesystem(Install, FsOptions),
}

type Install = fn(Arc<Shared>, Create, bool, FsOptions) -> Result<files::Files, HostError>;

/// Register the private filesystem. Use [`Sandbox::create_lite`] to omit JavaScript.
pub fn fs() -> Tool {
    FsOptions::default().into()
}

/// Filesystem settings.
#[derive(Default)]
pub struct FsOptions {
    /// Host storage that replaces the private tree for `fs`, guest `tools.fs` and Node
    /// `fs`. Creation rejects a backend with a store as [`HostError::Unsupported`].
    pub backend: Option<Arc<dyn files::backend::Backend>>,
    /// Absolute guest path where the backend appears. Defaults to `/work`. Creation rejects
    /// a root without a backend as [`HostError::Unsupported`].
    pub root: Option<String>,
}

impl From<FsOptions> for Tool {
    fn from(options: FsOptions) -> Self {
        Self(ToolKind::Filesystem(files::Files::install, options))
    }
}

/// Install the shell and its utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. A
/// script reaches files only with `fs` in its view and never runs a host program. Creation
/// rejects `sh` with a store as [`HostError::Unsupported`].
#[must_use]
pub fn sh() -> Tool {
    Tool(ToolKind::Shell)
}

/// Let guest `fetch` reach the hosts in `permissions.net` through `transport`. The sandbox
/// checks each hop, including every redirect, before the transport sees it, and follows at
/// most five redirects. Guests need the `web` feature. A host grant without this tool fails
/// creation as [`HostError::Unsupported`].
pub fn network<F>(transport: impl Fn(crate::net::Request) -> F + Send + Sync + 'static) -> Tool
where
    F: Future<Output = Result<crate::net::Response, ActionError>> + Send + 'static,
{
    Tool(ToolKind::Network(Arc::new(move |request| {
        Box::pin(transport(request)) as crate::net::Sending
    })))
}

/// A tsconfig `lib` name. [`Library::EsnextIntl`] and [`Library::EsnextTemporal`] select
/// one image.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Library {
    /// The language without host libraries.
    Esnext,
    /// `Intl`, in the image that also holds `Temporal`.
    EsnextIntl,
    /// `Temporal`, in the image that also holds `Intl`.
    EsnextTemporal,
    /// Node modules and globals, which include Web.
    Node,
    /// Web globals.
    Web,
}

impl Library {
    /// Report whether this build links the library. The `web`, `node` and `intl` features
    /// select the one image a native build holds.
    #[must_use]
    pub const fn linked(self) -> bool {
        match self {
            Self::Esnext => true,
            Self::EsnextIntl | Self::EsnextTemporal => cfg!(feature = "intl"),
            Self::Node => cfg!(feature = "node"),
            Self::Web => cfg!(feature = "web"),
        }
    }
}

/// Interpreter settings.
pub struct JavaScriptOptions {
    /// Accept TypeScript syntax in every run, cell and turn that does not opt out. Defaults to
    /// true.
    pub typescript: bool,
    /// Libraries the guest needs. Creation returns [`HostError::Unsupported`] for a library
    /// this build does not link.
    pub lib: Vec<Library>,
    /// A runtime image from [`crate::image::build`] that every cell starts from. Creation
    /// returns [`HostError::InvalidImage`] for an image another build wrote.
    pub image: Option<Arc<[u8]>>,
    /// Additional ceilings for manual cells and sessions.
    pub limits: crate::Limits,
    /// Maximum room for new writes.
    pub storage_bytes: Option<u32>,
}

impl Default for JavaScriptOptions {
    fn default() -> Self {
        Self {
            typescript: true,
            lib: Vec::new(),
            image: None,
            limits: crate::Limits::default(),
            storage_bytes: None,
        }
    }
}

/// Create a named tool. Register at least one action before installation.
pub fn tool(name: impl Into<String>) -> Tool {
    Tool(ToolKind::Custom(
        name.into(),
        Vec::new(),
        Vec::new(),
        Vec::new(),
    ))
}

fn valid_name(name: &str) -> bool {
    // Match the guest proxy and the TypeScript tool registry.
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

impl Tool {
    /// Register a custom action. Its input type is its schema: serde reads the guest's
    /// argument into `T`, and a mismatch rejects the call with `Invalid input: ...` before
    /// the handler runs. `Value` accepts any JSON. Installation rejects duplicate names and
    /// attempts to extend a built-in tool. Each call owns its future, so calls can overlap.
    /// Cancellation drops the future.
    #[must_use]
    pub fn action<T, F>(
        mut self,
        name: impl Into<String>,
        handler: impl Fn(Invocation, T) -> F + Send + Sync + 'static,
    ) -> Self
    where
        T: DeserializeOwned,
        F: Future<Output = Result<Value, ActionError>> + Send + 'static,
    {
        let ToolKind::Custom(_, actions, _, declared) = &mut self.0 else {
            return Self(ToolKind::Invalid);
        };
        let name = name.into();
        declared.push(Declared {
            name: name.clone(),
            ..Declared::default()
        });
        actions.push((
            name,
            Box::new(move |context, input| match parse::<T>(input) {
                Ok(input) => Box::pin(handler(context, input)),
                Err(error) => Box::pin(std::future::ready(Err(error))),
            }),
        ));
        self
    }

    /// Register a synchronous action. Guests call it without `await` and read its value at
    /// once, so the handler takes only its input, read into `T` as [`Tool::action`] reads it.
    /// Guests need the `web` feature's bridge. Installation rejects a tool that mixes
    /// synchronous and asynchronous actions.
    #[must_use]
    pub fn sync_action<T: DeserializeOwned>(
        mut self,
        name: impl Into<String>,
        handler: impl Fn(T) -> Result<Value, ActionError> + Send + Sync + 'static,
    ) -> Self {
        let ToolKind::Custom(_, actions, sync, declared) = &mut self.0 else {
            return Self(ToolKind::Invalid);
        };
        let name = name.into();
        declared.push(Declared {
            name: name.clone(),
            ..Declared::default()
        });
        let handler: SyncHandler = Arc::new(move |input| handler(parse(input)?));
        let host = Arc::clone(&handler);
        actions.push((
            name.clone(),
            Box::new(move |_, input| Box::pin(std::future::ready(host(input)))),
        ));
        sync.push((name, handler));
        self
    }
}

impl Tool {
    /// Describe the action registered last. [`View::declarations`] writes the text as its doc
    /// comment. Installation rejects a tool without an action as [`HostError::Unsupported`].
    #[must_use]
    pub fn description(mut self, text: impl Into<String>) -> Self {
        match &mut self.0 {
            ToolKind::Custom(_, _, _, declared) if !declared.is_empty() => {
                if let Some(last) = declared.last_mut() {
                    last.description = text.into();
                }
                self
            }
            _ => Self(ToolKind::Invalid),
        }
    }

    /// Give the action registered last a JSON Schema for its input, which
    /// [`View::declarations`] renders as the input's type. Installation rejects text that is
    /// not JSON, or JSON nested past 127 levels, as [`HostError::Unsupported`]. The schema
    /// only declares the input. The handler's input type still parses it.
    #[must_use]
    pub fn schema(mut self, json: impl Into<String>) -> Self {
        let json = json.into();
        if serde_json::from_str::<Value>(&json).is_err() {
            return Self(ToolKind::Invalid);
        }
        match &mut self.0 {
            ToolKind::Custom(_, _, _, declared) if !declared.is_empty() => {
                if let Some(last) = declared.last_mut() {
                    last.schema = Some(json);
                }
                self
            }
            _ => Self(ToolKind::Invalid),
        }
    }
}

fn parse<T: DeserializeOwned>(input: Value) -> Result<T, ActionError> {
    serde_json::from_value(input).map_err(|error| ActionError(format!("Invalid input: {error}")))
}

impl From<JavaScriptOptions> for Tool {
    fn from(options: JavaScriptOptions) -> Self {
        Self(ToolKind::JavaScript(Box::new(options)))
    }
}

/// Register the built-in interpreter with default settings.
pub fn javascript() -> Tool {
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

/// Configure shipped tools and freeze the machine's grants.
#[derive(Default)]
pub struct Create {
    /// Host-owned storage for private files and edit receipts.
    pub store: Option<Store>,
    /// Machine name within the store. Defaults to `default` for stored owners.
    pub id: Option<String>,
    /// Explicit registrations replace matching defaults. Lite installs only these tools.
    pub tools: Vec<Tool>,
    /// Seed absolute paths under /work in order. Duplicate paths fail creation.
    pub files: Vec<(String, Vec<u8>)>,
    /// Directory for relative paths. Defaults to /work.
    pub cwd: Option<String>,
    /// Private reads and writes by default.
    pub permissions: Option<files::Permissions>,
    /// Initial ceilings.
    pub limits: Limits,
    /// Variables that Node runs read from `process.env`. The host's environment never leaks in.
    pub env: BTreeMap<String, String>,
    /// Every run reads this clock instead of the host's.
    pub clock: Option<crate::Clock>,
    /// Every run draws these numbers and bytes instead of the system's entropy.
    pub random: Option<crate::Random>,
}

impl Create {
    /// Register the supplied tools.
    #[must_use]
    pub fn tools(mut self, tools: Vec<Tool>) -> Self {
        self.tools = tools;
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

// Keep a subset of a view's names. A name outside the view widens it.
fn subset(names: Vec<String>, allowed: &[String]) -> Result<Vec<String>, HostError> {
    let mut seen = BTreeSet::new();
    if names
        .iter()
        .any(|name| name.is_empty() || !seen.insert(name.as_str()))
    {
        return Err(HostError::Unsupported);
    }
    if names.iter().any(|name| !allowed.contains(name)) {
        return Err(HostError::Denied);
    }
    Ok(names)
}

// Run names exclude control characters, so a journal key has one reading.
fn valid_run(run: &str) -> bool {
    !run.is_empty() && run.len() <= 255 && !run.chars().any(char::is_control)
}

fn hosts(names: Option<Vec<String>>) -> Result<Vec<String>, HostError> {
    let names = names.unwrap_or_default();
    let bad = |c: char| !(c.is_ascii_lowercase() || c.is_ascii_digit() || c == '.' || c == '-');
    if names.iter().any(|name| name.contains(bad)) {
        return Err(HostError::Unsupported);
    }
    subset(names.clone(), &names)
}

fn environment(env: &BTreeMap<String, String>) -> Result<Vec<String>, HostError> {
    for (name, value) in env {
        if name.is_empty() || name.contains(['=', '\0']) || value.contains('\0') {
            return Err(HostError::Unsupported);
        }
    }
    Ok(env.keys().cloned().collect())
}

/// Each omitted list inherits its parent. An empty list removes every name in that list.
#[derive(Default)]
pub struct Scope {
    /// Change the directory for relative paths.
    pub cwd: Option<String>,
    /// Restrict the private roots. Empty grants deny all file access.
    pub permissions: Option<files::Permissions>,
    /// Keep only these tools.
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
    /// Name this run's effects. On a sandbox with a store, each `fetch` hop is saved under
    /// the name, the order of the run's `fetch` calls and the hop. A rerun with the same name
    /// returns saved replies. A hop sent without a saved reply refuses as `Uncertain` and
    /// never goes out again. Without a store, [`HostError::Unsupported`].
    pub id: Option<String>,
    /// Immutable JSON for this run alone, read as `context` from `zembed:cell`.
    pub context: Option<Value>,
    /// Single-use binary inputs for this run, as for `SpawnOptions::bytes`.
    pub bytes: crate::Bytes,
    /// Observe each event once in emission order, including `cell.emit` messages.
    pub on_event: Option<crate::EventHandler<'a>>,
    /// Keep only these tools for this invocation.
    pub tools: Option<Vec<String>>,
    /// Narrow resource ceilings for this invocation.
    pub limits: Limits,
    /// Completion interrupts slices and pending calls.
    pub cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
}

impl<'a> Exec<'a> {
    /// Name this run's effects, as [`Exec::id`] describes.
    #[must_use]
    pub fn id(mut self, id: impl Into<String>) -> Self {
        self.id = Some(id.into());
        self
    }

    /// Lower the fuel ceiling for this run.
    #[must_use]
    pub const fn fuel(mut self, fuel: u64) -> Self {
        self.limits.fuel = Some(fuel);
        self
    }

    /// Keep only the named tools, including `js` for this run.
    #[must_use]
    pub fn tools(mut self, tools: Vec<String>) -> Self {
        self.tools = Some(tools);
        self
    }

    /// Attach immutable JSON that the run reads from `zembed:cell`.
    #[must_use]
    pub fn context(mut self, context: Value) -> Self {
        self.context = Some(context);
        self
    }

    /// Add a single-use binary input that the run takes once from `zembed:cell`.
    #[must_use]
    pub fn bytes(mut self, name: impl Into<String>, data: impl Into<Vec<u8>>) -> Self {
        self.bytes.insert(name.into(), data.into());
        self
    }

    /// Observe each event as the run emits it.
    #[must_use]
    pub fn on_event(mut self, handler: impl FnMut(&crate::Event) + Send + 'a) -> Self {
        self.on_event = Some(Box::new(handler));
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
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Limit {
    /// Instruction budget.
    Fuel,
    /// Guest heap.
    MemoryBytes,
    /// Concurrent pending calls or the shared action budget.
    Operations,
    /// Report or aggregate output size.
    OutputBytes,
}

impl Limit {
    pub(crate) const fn name(self) -> &'static str {
        match self {
            Self::Fuel => "fuel",
            Self::MemoryBytes => "memoryBytes",
            Self::Operations => "operations",
            Self::OutputBytes => "outputBytes",
        }
    }
}

/// A stop the driver decides before the engine finishes.
pub(crate) enum Stop {
    Denied(String),
    Invalid,
    Limited(Limit),
}

/// The JSON a guest parent receives from `js.exec`, in the key order every SDK writes.
#[derive(serde::Serialize)]
struct Wire<'a> {
    status: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<WireFailure<'a>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    tool: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    limit: Option<&'static str>,
    output: Vec<WireOutput<'a>>,
    logs: Vec<WireLog<'a>>,
    stored: &'a crate::Stored,
    #[serde(skip_serializing_if = "Option::is_none")]
    value: Option<&'a Value>,
}

#[derive(serde::Serialize)]
struct WireLog<'a> {
    level: &'static str,
    text: &'a str,
}

#[derive(serde::Serialize)]
struct WireFailure<'a> {
    message: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    stack: Option<&'a str>,
}

#[derive(serde::Serialize)]
#[serde(tag = "type", rename_all = "lowercase")]
enum WireOutput<'a> {
    Text {
        text: &'a str,
    },
    Image {
        #[serde(rename = "dataUrl")]
        data_url: &'a str,
        detail: &'a str,
    },
    Audio {
        #[serde(rename = "dataUrl")]
        data_url: &'a str,
    },
}

/// Serialize a guest result. Host failures have no wire form and return `None`.
fn wire(result: &Result<crate::Run, crate::RunError>) -> Option<Result<Box<RawValue>, HostError>> {
    use crate::RunError;
    let empty = crate::Stored::new();
    let mut wire = Wire {
        status: "ok",
        error: None,
        tool: None,
        limit: None,
        output: vec![],
        logs: vec![],
        stored: &empty,
        value: None,
    };
    match result {
        Ok(run) => {
            wire.stored = &run.stored;
            wire.value = run.value.as_ref();
        }
        Err(RunError::Failed { error, .. }) => {
            wire.status = "failed";
            wire.error = Some(WireFailure {
                message: &error.message,
                stack: error.stack.as_deref(),
            });
        }
        Err(RunError::Denied { tool, .. }) => {
            wire.status = "denied";
            wire.tool = Some(tool);
        }
        Err(RunError::Limited { limit, .. }) => {
            wire.status = "limited";
            wire.limit = Some(limit.name());
        }
        Err(RunError::Cancelled { .. }) => wire.status = "cancelled",
        Err(RunError::Host(_)) => return None,
    }
    let (output, logs) = match result {
        Ok(run) => (run.output.as_slice(), run.logs.as_slice()),
        Err(error) => (error.output(), error.logs()),
    };
    wire.logs = logs
        .iter()
        .map(|line| WireLog {
            level: line.level.name(),
            text: &line.text,
        })
        .collect();
    wire.output = output
        .iter()
        .map(|item| match item {
            Output::Text(text) => WireOutput::Text { text },
            Output::Image { data_url, detail } => WireOutput::Image { data_url, detail },
            Output::Audio { data_url } => WireOutput::Audio { data_url },
        })
        .collect();
    Some(serde_json::value::to_raw_value(&wire).map_err(|_| HostError::Limit))
}

/// Failure to admit or drive a run.
#[derive(Debug, PartialEq, Eq)]
pub enum HostError {
    /// A custom tool rejected the invocation.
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
    /// A path component is not a directory.
    NotDirectory,
    /// The operation requires a regular file.
    IsDirectory,
    /// A directory still contains entries.
    NotEmpty,
    /// An exclusive operation found an existing entry.
    Exists,
    /// A path follows more than 40 symbolic links.
    Loop,
    /// Zero, too small or expanded resource limit.
    Limit,
    /// Malformed shell source.
    Syntax,
    /// Invalid registration.
    Unsupported,
    /// The runtime image belongs to another build or library, or its bytes are damaged.
    InvalidImage,
    /// Image setup failed. The text holds the setup error's name and message, for example
    /// `ClockDuringSetup: ...`.
    ImageSetup(String),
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
    pub permissions: Option<files::Roots>,
    /// Effective ceilings, including inherited defaults.
    pub limits: Limits,
    /// Variable names that Node runs read from `process.env`.
    pub env: Vec<String>,
    /// Hostnames that guest `fetch` may reach.
    pub net: Vec<String>,
    /// Allowed interpreters.
    pub languages: Vec<String>,
    /// Granted custom tools.
    pub tools: Vec<String>,
}

#[derive(Clone)]
struct Grants {
    #[cfg(feature = "node")]
    workspace: Arc<crate::providers::Adapter>,
    budget: Option<Arc<Budget>>,
    depth: u8,
    capabilities: Arc<Capabilities>,
    files: bool,
    fuel: u64,
    memory: u32,
}

impl Grants {
    fn names(&self) -> Vec<&str> {
        // Guests reach JavaScript, not the shell, through `sandbox`.
        self.capabilities
            .languages
            .iter()
            .map(String::as_str)
            .filter(|name| *name == "js")
            .chain(self.files.then_some("fs"))
            .chain(self.capabilities.tools.iter().map(String::as_str))
            .collect()
    }

    fn narrow(&self, options: Scope) -> Result<Self, HostError> {
        let mut child = self.clone();
        if let Some(names) = options.tools {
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
                "js" | "sh" => !caps.languages.contains(name),
                _ => !caps.tools.contains(name),
            }) {
                return Err(HostError::Denied);
            }
            child.files = seen.contains("fs");
            caps.languages.retain(|p| seen.contains(p.as_str()));
            caps.tools.retain(|p| seen.contains(p.as_str()));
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
    binding: std::hash::RandomState,
    pub(crate) journal: Option<Arc<native::Journal>>,
    pub(crate) image: native::Image,
    #[cfg(feature = "web")]
    env: BTreeMap<String, String>,
    actions: BTreeMap<String, Handler>,
    /// The only path from guest `fetch` to the network.
    network: Option<crate::net::Transport>,
    /// The store and machine name that keep network receipts beside the private files.
    receipts: Option<(Store, String)>,
    /// Synchronous tools, which answer through the bridge during a guest's step.
    pub(crate) sync: SyncTools,
    /// Custom tools' declarations in registration order.
    declared: Vec<DeclaredTool>,
    language: Language,
    active: Mutex<Active>,
}

impl Shared {
    /// A module is TypeScript unless the call or the sandbox opts out.
    pub(crate) fn language(&self, typescript: Option<bool>) -> Language {
        if typescript.unwrap_or(self.language == Language::Ts) {
            Language::Ts
        } else {
            Language::Js
        }
    }

    // A view keeps names. Each cell borrows only the matching owner values.
    #[cfg(feature = "web")]
    fn environment(&self, names: &[String]) -> BTreeMap<String, String> {
        let mut env = self.env.clone();
        env.retain(|name, _| names.contains(name));
        env
    }

    /// The synchronous tools among `granted`, for one cell's bridge.
    #[cfg(feature = "web")]
    pub(crate) fn sync_tools(&self, granted: &[String]) -> Arc<SyncTools> {
        let mut tools = self.sync.clone();
        tools.retain(|name, _| granted.contains(name));
        Arc::new(tools)
    }

    /// The guest's list of granted synchronous tools.
    pub(crate) fn sync_names<'a>(&'a self, granted: &[String]) -> Vec<&'a str> {
        self.sync
            .keys()
            .filter(|name| granted.contains(name))
            .map(String::as_str)
            .collect()
    }

    pub(crate) fn check(&self) -> Result<(), Error> {
        if self.lock().closed {
            return Err(Error::Closed);
        }
        Ok(())
    }

    pub(crate) async fn drive_session<T, E: From<Error>>(
        &self,
        work: impl Future<Output = Result<T, E>>,
    ) -> Result<T, E> {
        let mut registration =
            Registration::start(self, &Branch::default()).map_err(|error| match error {
                HostError::Limit => Error::Limit,
                _ => Error::Closed,
            })?;
        let mut future = pin!(work);
        poll_fn(|cx| {
            if registration.closed(cx.waker()) {
                return Poll::Ready(Err(Error::Canceled.into()));
            }
            let result = future.as_mut().poll(cx);
            // A close during the poll fails the turn's settlement. Report it as a fresh run does.
            if self.lock().closed {
                return Poll::Ready(Err(Error::Canceled.into()));
            }
            result
        })
        .await
    }

    fn lock(&self) -> MutexGuard<'_, Active> {
        self.active.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

/// Sandbox owner. Views share its tools and lifetime.
pub struct Sandbox {
    /// The selected machine name, absent without a store.
    pub id: Option<String>,
    /// The owner can also drive cells and persistent sessions.
    pub js: JavaScript,
}

/// The machine's JavaScript tool. Views only borrow its isolated execution API.
pub struct JavaScript {
    view: View,
    pub(crate) limits: crate::Limits,
    pub(crate) storage_bytes: Option<u32>,
}

impl Deref for JavaScript {
    type Target = Scoped;
    fn deref(&self) -> &Scoped {
        &self.view.js
    }
}

impl JavaScript {
    pub(crate) fn names(&self) -> Vec<&str> {
        self.grants.names()
    }

    pub(crate) fn sync_names(&self) -> Vec<&str> {
        self.shared.sync_names(&self.grants.capabilities.tools)
    }

    #[cfg(feature = "web")]
    pub(crate) fn providers(&self) -> crate::providers::Adapter {
        let host = crate::providers::Adapter {
            host: crate::providers::Host::default(),
            env: self.shared.environment(&self.grants.capabilities.env),
            random: self.shared.journal.as_ref().and_then(|j| j.random.clone()),
            private: false,
            tools: self.shared.sync_tools(&self.grants.capabilities.tools),
            tape: None,
        };
        #[cfg(feature = "node")]
        let host = self.fs.workspace(host);
        host
    }

    pub(crate) fn check(&self) -> Result<(), Error> {
        self.shared.check()?;
        if !self.grants.capabilities.languages.iter().any(|p| p == "js") {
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

    /// Configure one tool and keep the other defaults.
    ///
    /// # Errors
    /// Rejects invalid registrations and ceilings.
    pub fn with_tool(tool: impl Into<Tool>) -> Result<Self, HostError> {
        Self::create(Create::default().tools(vec![tool.into()]))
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

    /// Install only explicit tools. An empty list grants neither files nor JavaScript.
    ///
    /// # Errors
    /// Rejects duplicate tools, invalid grants and file options without a filesystem.
    pub fn create_lite(options: Create) -> Result<Self, HostError> {
        Self::install::<false>(options, false)
    }

    /// Claim a stored volume with explicit tools only.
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
        let mut network = None;
        let mut shell = false;
        let mut custom = Vec::new();
        let mut actions = BTreeMap::new();
        let mut sync_tools = SyncTools::new();
        let mut declared = Vec::new();
        for Tool(tool) in std::mem::take(&mut options.tools) {
            match tool {
                ToolKind::Custom(name, handlers, sync, actions_declared) => {
                    if !valid_name(&name)
                        || matches!(
                            name.as_str(),
                            "js" | "fs"
                                | "sh"
                                | "net"
                                | "scope"
                                | "close"
                                | "capabilities"
                                | "declarations"
                                | "id"
                                | "invoke"
                                | "revoke"
                        )
                        || handlers.is_empty()
                        || custom.contains(&name)
                        || (!sync.is_empty() && sync.len() != handlers.len())
                    {
                        return Err(HostError::Unsupported);
                    }
                    let is_sync = !sync.is_empty();
                    if is_sync {
                        sync_tools.insert(name.clone(), sync.into_iter().collect());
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
                    declared.push(DeclaredTool {
                        name: name.clone(),
                        sync: is_sync,
                        actions: actions_declared,
                    });
                    custom.push(name);
                }
                ToolKind::JavaScript(value) if js.is_none() => js = Some(value),
                ToolKind::Network(transport) if network.is_none() => {
                    network = Some(transport);
                    custom.push("net".into());
                }
                ToolKind::Filesystem(install, backend) if files.is_none() => {
                    files = Some((install, backend));
                }
                ToolKind::Shell if !shell => shell = true,
                _ => return Err(HostError::Unsupported),
            }
        }
        if DEFAULTS {
            files.get_or_insert((files::Files::install, FsOptions::default()));
        }
        if files.is_none()
            && (id.is_some()
                || !options.files.is_empty()
                || options.cwd.is_some()
                || options
                    .permissions
                    .as_ref()
                    .is_some_and(|p| p.files().is_some()))
        {
            return Err(HostError::Unsupported);
        }
        // A stored volume publishes each commit through its owner, which a script would bypass.
        if shell && options.store.is_some() {
            return Err(HostError::Unsupported);
        }
        let net = hosts(options.permissions.as_ref().and_then(|p| p.net.clone()))?;
        // A grant without a transport could never send, so it is a configuration error.
        if !net.is_empty() && network.is_none() {
            return Err(HostError::Unsupported);
        }
        let mut languages: Vec<String> = Vec::new();
        if DEFAULTS || js.is_some() {
            languages.push("js".into());
        }
        if shell {
            languages.push("sh".into());
        }
        let tool = js.unwrap_or_default();
        if !tool.lib.iter().all(|lib| lib.linked()) {
            return Err(HostError::Unsupported);
        }
        if let Some(image) = &tool.image {
            crate::image::validate(image)?;
        }
        let grants = Grants {
            #[cfg(feature = "node")]
            workspace: Arc::new(crate::providers::Adapter {
                host: crate::providers::Host::default(),
                env: options.env.clone(),
                random: options.random.clone(),
                private: false,
                tools: Arc::default(),
                tape: None,
            }),
            budget: None,
            depth: 0,
            capabilities: Arc::new(Capabilities {
                cwd: None,
                permissions: None,
                limits: Limits::default(),
                env: environment(&options.env)?,
                net,
                languages,
                tools: custom,
            }),
            files: files.is_some(),
            fuel: 10_000_000_000,
            memory: 64 << 20,
        }
        .narrow(Scope {
            limits: options.limits,
            ..Scope::default()
        })?;
        let mut limits = tool.limits;
        // Cell.budget adds an interval. A zero result cannot express a finite ceiling.
        let checks = (grants.fuel / 10_000).saturating_sub(1);
        limits.max_checks = if limits.max_checks == 0 {
            checks
        } else {
            limits.max_checks.min(checks)
        };
        limits.memory_bytes = limits.memory_bytes.min(u64::from(grants.memory));
        let journal = (options.clock.is_some() || options.random.is_some()).then(|| {
            Arc::new(native::Journal {
                clock: options.clock.clone(),
                random: options.random.clone(),
            })
        });
        let shared = Arc::new(Shared {
            binding: std::hash::RandomState::new(),
            journal,
            image: tool.image.clone(),
            #[cfg(feature = "web")]
            env: options.env.clone(),
            actions,
            network,
            receipts: options.store.clone().zip(id.clone()),
            sync: sync_tools,
            declared,
            language: if tool.typescript {
                Language::Ts
            } else {
                Language::Js
            },
            active: Mutex::default(),
        });
        let fs = if let Some((install, backend)) = files {
            install(Arc::clone(&shared), options, restore, backend)?
        } else {
            // Without fs the shell keeps its utilities on a volume it names no file in.
            if shell {
                shared.lock().volume = Some(native::Volume::open()?);
            }
            files::Files::disabled(Arc::clone(&shared))
        };
        Ok(Self {
            id,
            js: JavaScript {
                view: View::new(shared, fs, grants),
                limits,
                storage_bytes: tool.storage_bytes,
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
    /// Private files. Unregistered and disabled tools deny calls.
    pub fs: files::Files,
    /// Scoped JavaScript interpreter.
    pub js: Scoped,
    /// Shell scripts on the view's private files. Without [`sh`] every script is denied.
    pub sh: Shell,
}

/// A finished script.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShellResult {
    /// The exit code of the last command, or the argument of `exit`.
    pub exit_code: u8,
    /// Standard output, decoded as UTF-8. Invalid bytes become U+FFFD.
    pub stdout: String,
    /// Standard error, decoded as UTF-8. Invalid bytes become U+FFFD.
    pub stderr: String,
}

/// Runs scripts with one view's file grants, fuel and memory.
pub struct Shell {
    files: files::Files,
    granted: bool,
    fuel: u64,
    memory: u32,
}

impl Shell {
    /// Run `source` to its end as `sh -c` runs it. Holds the owner's lock for the whole script.
    /// A failed command, an unknown one, malformed source and a denied path end with bash's
    /// message and status, and no command ever reaches the host.
    ///
    /// # Errors
    /// [`HostError::Denied`] without [`sh`], [`HostError::Closed`] on a revoked view, and
    /// [`HostError::Limit`] when the script runs out of fuel or memory.
    pub fn exec(&self, source: &str) -> Result<ShellResult, HostError> {
        if !self.granted {
            self.files.script(None)?;
            return Err(HostError::Denied);
        }
        let script = self.files.script(Some(files::Script {
            source,
            fuel: self.fuel,
            memory: self.memory,
        }))?;
        let text = |bytes: Vec<u8>| String::from_utf8_lossy(&bytes).into_owned();
        Ok(ShellResult {
            exit_code: script.exit_code,
            stdout: text(script.stdout),
            stderr: text(script.stderr),
        })
    }
}

impl View {
    fn new(shared: Arc<Shared>, fs: files::Files, mut grants: Grants) -> Self {
        let caps = Arc::make_mut(&mut grants.capabilities);
        caps.limits = Limits {
            fuel: Some(grants.fuel),
            memory_bytes: Some(grants.memory),
        };
        caps.cwd = fs.access.as_ref().map(|a| a.cwd.clone());
        caps.permissions = fs.access.as_ref().map(|a| files::Roots {
            read: a.read.split_terminator('\0').map(str::to_owned).collect(),
            write: a.write.split_terminator('\0').map(str::to_owned).collect(),
        });
        // Guest file calls reserve their own budget, so only the handler's view is metered.
        let mut inner = fs.clone();
        inner.meter = None;
        let sh = Shell {
            files: inner.clone(),
            granted: grants.capabilities.languages.iter().any(|p| p == "sh"),
            fuel: grants.fuel,
            memory: grants.memory,
        };
        Self {
            js: Scoped {
                shared,
                fs: inner,
                grants,
            },
            fs,
            sh,
        }
    }

    /// Close this view and its descendants. Repeated calls have no effect.
    /// Revoking the root closes the owner. Only affected operations receive a wakeup.
    /// Active JavaScript runs return [`RunError::Cancelled`]. Pending native calls and new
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
    /// Rejects missing tools, closed owners, exhausted budgets and failed actions.
    pub async fn invoke(&self, name: &str, input: Value) -> Result<Value, HostError> {
        self.check()?;
        let driver = self.js.driver(self.js.grants.clone(), false);
        if !driver.allows(name) {
            return Err(HostError::Denied);
        }
        let id = driver.reserve(&input)?;
        match driver.action(name, id, input).await? {
            Reply::Json(value) => Ok(value),
            Reply::Wire(raw) => serde_json::from_str(raw.get()).map_err(|_| HostError::Limit),
        }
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

    /// Return one TypeScript declaration of the tools this view grants, for a model or for a
    /// type checker the host runs. Cells erase types and never check them. Each action declares
    /// its [`Tool::description`] and its [`Tool::schema`], and an action without a schema
    /// declares an optional `unknown` input. The Zig and TypeScript SDKs share the renderer.
    ///
    /// # Errors
    /// Returns [`HostError::Limit`] when the renderer runs out of memory.
    pub fn declarations(&self) -> Result<String, HostError> {
        let caps = &self.js.grants.capabilities;
        let tools: Vec<&DeclaredTool> = self
            .js
            .shared
            .declared
            .iter()
            .filter(|tool| caps.tools.contains(&tool.name))
            .collect();
        let document = serde_json::json!({
            "fs": self.js.grants.files,
            "js": caps.languages.iter().any(|name| name == "js"),
            "net": caps.tools.iter().any(|name| name == "net").then_some(&caps.net),
            "tools": tools,
        });
        native::declarations(document.to_string().as_bytes())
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
        let mut grants = self.js.grants.narrow(Scope {
            tools: options.tools,
            limits: options.limits,
            ..Scope::default()
        })?;
        let caps = Arc::make_mut(&mut grants.capabilities);
        if let Some(names) = permissions.as_ref().and_then(|p| p.env.clone()) {
            caps.env = subset(names, &caps.env)?;
        }
        if let Some(names) = permissions.as_ref().and_then(|p| p.net.clone()) {
            caps.net = subset(names, &caps.net)?;
        }
        let permissions = permissions.filter(|p| p.files().is_some());
        let mut fs = self.js.fs.scope(cwd, permissions.as_ref(), grants.files)?;
        fs.branch = self.js.fs.branch.child();
        fs.meter.clone_from(&self.fs.meter);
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
    /// and return [`RunError::Cancelled`] without output once a run starts.
    ///
    /// # Errors
    /// Returns [`RunError::Failed`], [`RunError::Denied`], [`RunError::Limited`] or
    /// [`RunError::Cancelled`] when the guest stops early, and [`RunError::Host`] with
    /// [`HostError::Closed`] if the view expires before admission or on other host failures.
    pub async fn exec(&self, source: &str) -> Result<Run, RunError> {
        self.exec_with(source, Exec::default()).await
    }

    /// Run a fresh module with narrower grants or a cancellation signal.
    /// Handler calls share their caller's budgets and count as one action.
    ///
    /// # Errors
    /// Returns the guest stops of [`Self::exec`], and [`RunError::Host`] for admission errors
    /// before dispatch and driver errors on host failure.
    pub async fn exec_with(&self, source: &str, options: Exec<'_>) -> Result<Run, RunError> {
        if self.shared.lock().closed || self.fs.branch.revoked() {
            return Err(HostError::Closed.into());
        }
        let mut grants = self.admit_js(options.tools.clone(), options.limits)?;
        let inputs = crate::Inputs::new(options.context.as_ref(), &options.bytes)
            .map_err(HostError::Driver)?;
        // Only the owner's views name a run. A name without a store would journal nothing.
        if let Some(run) = &options.id
            && (grants.budget.is_some() || self.shared.receipts.is_none() || !valid_run(run))
        {
            return Err(HostError::Unsupported.into());
        }
        if let Some(budget) = &grants.budget {
            grants.depth += 1;
            if grants.depth > 16 {
                return Err(HostError::Limit.into());
            }
            let mut input = serde_json::Map::new();
            input.insert("source".into(), source.into());
            if let Some(tools) = options.tools {
                input.insert("tools".into(), tools.into());
            }
            let mut limits = serde_json::Map::new();
            if let Some(fuel) = options.limits.fuel {
                limits.insert("fuel".into(), fuel.into());
            }
            if let Some(memory) = options.limits.memory_bytes {
                limits.insert("memoryBytes".into(), memory.into());
            }
            if !limits.is_empty() {
                input.insert("limits".into(), limits.into());
            }
            // The guest wire carries no bytes or callbacks. Charge the context it would carry.
            if let Some(context) = options.context {
                input.insert("context".into(), context);
            }
            budget.charge(Budget::length(&Value::Object(input))?, true)?;
        }
        let fresh = Fresh {
            inputs,
            on_event: options.on_event,
            run: options.id,
        };
        let result = self.drive(source, grants, fresh, options.cancel).await;
        if let (Some(budget), Some(reply)) = (&self.grants.budget, wire(&result)) {
            budget.charge(Budget::size(reply?.get())?, false)?;
        }
        result
    }

    fn child_input<'a>(&self, input: &'a Value) -> Result<ChildInput<'a>, HostError> {
        let invalid = HostError::Unsupported;
        let mut source = None;
        let mut context = None;
        let mut bytes = crate::Bytes::new();
        let mut tools = None;
        let mut limits = Limits::default();
        for (key, value) in input.as_object().ok_or(HostError::Unsupported)? {
            match key.as_str() {
                "source" => source = value.as_str(),
                "context" => context = Some(value),
                // The guest prelude sends each handle as base64.
                "bytes" => {
                    for (name, text) in value.as_object().ok_or(HostError::Unsupported)? {
                        let data = text.as_str().and_then(crate::unbase64);
                        bytes.insert(name.clone(), data.ok_or(HostError::Unsupported)?);
                    }
                }
                "tools" => {
                    tools = Some(
                        serde::Deserialize::deserialize(value)
                            .map_err(|_| HostError::Unsupported)?,
                    );
                }
                "limits" => {
                    for (name, number) in value.as_object().ok_or(HostError::Unsupported)? {
                        let n = number.as_u64().ok_or(HostError::Unsupported)?;
                        match name.as_str() {
                            "fuel" => limits.fuel = Some(n),
                            "memoryBytes" => {
                                limits.memory_bytes =
                                    Some(u32::try_from(n).map_err(|_| HostError::Limit)?);
                            }
                            _ => return Err(invalid),
                        }
                    }
                }
                _ => return Err(invalid),
            }
        }
        let inputs = crate::Inputs::new(context, &bytes).map_err(HostError::Driver)?;
        Ok(ChildInput {
            source: source.ok_or(invalid)?,
            grants: self.admit_js(tools, limits)?,
            inputs,
        })
    }

    fn admit_js(&self, tools: Option<Vec<String>>, limits: Limits) -> Result<Grants, HostError> {
        let grants = self.grants.narrow(Scope {
            tools,
            limits,
            ..Scope::default()
        })?;
        if grants.capabilities.languages.is_empty() {
            return Err(HostError::Denied);
        }
        Ok(grants)
    }

    async fn drive<'a>(
        &'a self,
        source: &'a str,
        grants: Grants,
        fresh: Fresh<'a>,
        mut cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
    ) -> Result<Run, RunError> {
        let mut registration = Registration::start(&self.shared, &self.fs.branch)?;
        let mut future = pin!(self.execute(grants, source, fresh));
        poll_fn(|cx| {
            let cancelled = || {
                Poll::Ready(Err(RunError::Cancelled {
                    output: vec![],
                    logs: vec![],
                }))
            };
            if registration.closed(cx.waker())
                || cancel
                    .as_mut()
                    .is_some_and(|c| c.as_mut().poll(cx).is_ready())
            {
                return cancelled();
            }
            let result = future.as_mut().poll(cx);
            if self.fs.branch.revoked() || self.shared.lock().closed {
                return cancelled();
            }
            result
        })
        .await
    }

    pub(crate) fn session_driver(
        &self,
        tools: Option<Vec<String>>,
        limits: crate::Limits,
        #[cfg(feature = "node")] workspace: Arc<crate::providers::Adapter>,
    ) -> Result<Driver, Error> {
        let mut grants = self
            .admit_js(tools, Limits::default())
            .map_err(|_| Error::Denied)?;
        #[cfg(feature = "node")]
        {
            grants.workspace = workspace;
        }
        grants.memory = u32::try_from(limits.memory_bytes).map_err(|_| Error::Open)?;
        if limits.max_checks != 0 {
            grants.fuel = grants.fuel.min((limits.max_checks + 1) * 10_000);
        }
        Ok(self.driver(grants, true))
    }

    /// The driver a manual cell's `next` loop runs supplied calls with. Unknown calls stay
    /// with the host. None when the view runs no JavaScript.
    pub(crate) fn supplied(&self, timers: crate::Timers) -> Option<Box<crate::run::Loop>> {
        let grants = self.admit_js(None, Limits::default()).ok()?;
        Some(crate::run::Loop::new(self.driver(grants, false), timers))
    }

    fn driver(&self, mut grants: Grants, session: bool) -> Driver {
        grants.depth += 1;
        let budget = grants
            .budget
            .get_or_insert_with(|| {
                Arc::new(Budget {
                    memory: grants.memory,
                    fuel: grants.fuel,
                    usage: Arc::default(),
                    tree: Mutex::default(),
                })
            })
            .clone();
        let mut fs = self.fs.clone();
        if !grants.files {
            fs.access = None;
        }
        Driver {
            view: Arc::new(View::new(Arc::clone(&self.shared), fs, grants)),
            session,
            budget,
            forwarded: Arc::default(),
            stop: None,
        }
    }

    async fn execute(
        &self,
        mut grants: Grants,
        source: &str,
        fresh: Fresh<'_>,
    ) -> Result<Run, RunError> {
        let mut handle = if let Some(budget) = &grants.budget {
            let child = budget.child(grants.memory, grants.fuel, &self.shared.image)?;
            // Descendants borrow the child's remaining fuel, not the root's unspent share.
            grants.budget = Some(Arc::new(Budget {
                memory: grants.memory,
                fuel: grants.fuel,
                usage: Arc::clone(&budget.usage),
                tree: Mutex::default(),
            }));
            match child {
                Ok(handle) => handle,
                Err(limit) => {
                    return Err(RunError::Limited {
                        limit,
                        output: vec![],
                        logs: vec![],
                        stored: crate::Stored::new(),
                    });
                }
            }
        } else {
            // Admission bounds memory and fuel, so opening fails only when the heap cannot
            // hold the image. That stops the run at its heap limit, as a child's does.
            match native::Handle::isolated(grants.memory, grants.fuel, self.shared.image.clone()) {
                Ok(handle) => handle,
                Err(Error::Open) => {
                    return Err(RunError::Limited {
                        limit: Limit::MemoryBytes,
                        output: vec![],
                        logs: vec![],
                        stored: crate::Stored::new(),
                    });
                }
                Err(other) => return Err(other.into()),
            }
        };
        handle.journal(self.shared.journal.as_ref());
        let names = grants.names();
        let sync = self.shared.sync_names(&grants.capabilities.tools);
        #[cfg(feature = "web")]
        let tools = self.shared.sync_tools(&grants.capabilities.tools);
        let context = serde_json::to_string(&FreshInit {
            ordered: true,
            room: 0,
            stored: [],
            grants: names,
            sync,
            context: fresh.inputs.context.as_deref(),
            bytes: &fresh.inputs.bytes,
        })
        .map_err(|_| Error::InvalidReport)?;
        let mut driver = self.driver(grants, false);
        if fresh.run.is_some() {
            driver.budget.lock().run = fresh.run;
        }
        // Fresh runs take the sandbox's random bytes, never a session's other providers.
        #[cfg(feature = "web")]
        {
            #[cfg(feature = "node")]
            let adapter = driver
                .view
                .fs
                .isolated_workspace(&driver.view.js.grants.workspace);
            #[cfg(not(feature = "node"))]
            let adapter = crate::providers::Adapter::default();
            handle.set_host(Arc::new(crate::providers::Adapter {
                env: self
                    .shared
                    .environment(&driver.view.js.grants.capabilities.env),
                random: self.shared.journal.as_ref().and_then(|j| j.random.clone()),
                tools,
                ..adapter
            }));
        }
        let status = handle.spawn(source, self.shared.language, &context)?;
        let mut cell = Cell::new(handle, None);
        cell.update(status)?;
        let options = ExecOptions {
            on_event: fresh.on_event,
            ..ExecOptions::default()
        };
        driver.drive(&mut cell, options, None).await
    }
}

// A guest's `js.exec` request after validation.
struct ChildInput<'a> {
    source: &'a str,
    grants: Grants,
    inputs: crate::Inputs,
}

// A fresh run's validated inputs, event hook and effect name.
struct Fresh<'a> {
    inputs: crate::Inputs,
    on_event: Option<crate::EventHandler<'a>>,
    run: Option<String>,
}

// The prelude's init JSON for a fresh run, which keeps no stored values.
#[derive(serde::Serialize)]
struct FreshInit<'a> {
    ordered: bool,
    room: u32,
    stored: [(); 0],
    grants: Vec<&'a str>,
    sync: Vec<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    context: Option<&'a serde_json::value::RawValue>,
    #[serde(skip_serializing_if = "BTreeMap::is_empty")]
    bytes: &'a BTreeMap<String, String>,
}

struct Budget {
    memory: u32,
    fuel: u64,
    usage: Arc<Mutex<Usage>>,
    tree: Mutex<Option<native::Tree>>,
}

#[derive(Default)]
struct Usage {
    calls: u32,
    bytes: u32,
    output: u64,
    /// The named run whose fetch calls the journal counts across the whole call tree.
    run: Option<String>,
    fetches: u32,
}

impl Budget {
    fn lock(&self) -> MutexGuard<'_, Usage> {
        self.usage.lock().unwrap_or_else(PoisonError::into_inner)
    }

    // A named run on a stored sandbox numbers its fetch calls across the call tree.
    fn receipts(&self, shared: &Shared) -> Option<crate::net::Receipts> {
        let (store, machine) = shared.receipts.clone()?;
        let mut usage = self.lock();
        let run = usage.run.clone()?;
        let sequence = usage.fetches;
        usage.fetches += 1;
        Some(crate::net::Receipts {
            store,
            machine,
            run,
            sequence,
        })
    }

    fn child(
        &self,
        memory: u32,
        fuel: u64,
        image: &native::Image,
    ) -> Result<Result<native::Handle, Limit>, Error> {
        let mut slot = self.tree.lock().unwrap_or_else(PoisonError::into_inner);
        // Only a native root lacks a parent cell at the first dispatch.
        let tree = match &*slot {
            Some(tree) => tree,
            None => slot.insert(native::Tree::new(self.memory, self.fuel, image.clone())?),
        };
        tree.child(memory, fuel)
    }

    fn charge(&self, bytes: u32, request: bool) -> Result<u32, HostError> {
        let mut used = self.lock();
        if (request && used.calls == 256) || bytes > (64 << 20) - used.bytes {
            return Err(HostError::Limit);
        }
        used.calls += u32::from(request);
        used.bytes += bytes;
        Ok(used.calls)
    }

    fn size(json: &str) -> Result<u32, HostError> {
        u32::try_from(json.len()).map_err(|_| HostError::Limit)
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

/// Dispatch and accounting for one automatic run and the actions it calls.
pub(crate) struct Driver {
    view: Arc<View>,
    session: bool,
    budget: Arc<Budget>,
    /// Messages from guest children, which the run delivers while it waits.
    forwarded: Arc<Mutex<Vec<crate::Event>>>,
    pub(crate) stop: Option<Stop>,
}

/// An action's reply. A nested run keeps its wire key order, which a JSON map would sort.
enum Reply {
    Json(Value),
    Wire(Box<RawValue>),
}

impl Driver {
    /// Take the messages guest children sent since the last call. They are already charged.
    pub(crate) fn forwarded(&self) -> Vec<crate::Event> {
        std::mem::take(
            &mut *self
                .forwarded
                .lock()
                .unwrap_or_else(PoisonError::into_inner),
        )
    }

    pub(crate) fn stopped(&self, run: Run) -> RunError {
        let Run {
            output,
            logs,
            stored,
            ..
        } = run;
        match &self.stop {
            Some(Stop::Denied(tool)) => RunError::Denied {
                tool: tool.clone(),
                output,
                logs,
                stored,
            },
            Some(Stop::Limited(limit)) => RunError::Limited {
                limit: *limit,
                output,
                logs,
                stored,
            },
            Some(Stop::Invalid) | None => RunError::Failed {
                error: crate::Failure::from("Invalid js.exec request.".to_owned()),
                output,
                logs,
                stored,
            },
        }
    }

    pub(crate) fn files_enabled(&self) -> bool {
        self.view.js.grants.files
    }

    pub(crate) fn share(&self, handle: &mut native::Handle) -> Result<(), Error> {
        let mut slot = self
            .budget
            .tree
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if slot.is_none() {
            *slot = Some(handle.share()?);
        }
        Ok(())
    }

    pub(crate) fn output(&self, bytes: u64) -> bool {
        let mut usage = self.budget.lock();
        usage.output = usage.output.saturating_add(bytes);
        usage.output <= 16 << 20
    }

    pub(crate) fn allows(&self, name: &str) -> bool {
        if name == "js.exec" {
            return self.view.capabilities().languages.iter().any(|p| p == "js");
        }
        if name == "net.fetch" {
            return self.view.js.shared.network.is_some()
                && self.view.capabilities().tools.iter().any(|p| p == "net");
        }
        if files::Files::allows(name) {
            return self.view.js.grants.files;
        }
        name.split_once('.').is_some_and(|(tool, _)| {
            self.view.capabilities().tools.iter().any(|p| p == tool)
                && self.view.js.shared.actions.contains_key(name)
        })
    }

    fn reserve(&self, input: &Value) -> Result<u32, HostError> {
        if self.view.js.grants.depth > 16 {
            return Err(HostError::Limit);
        }
        self.budget.charge(Budget::length(input)?, true)
    }

    pub(crate) fn admit(&mut self, call: &Call) -> bool {
        // Every run fires timers. A session rejects an unknown tool's promise, and a fresh run
        // stops at the call.
        let Call::Tool { tool, input, .. } = call else {
            return true;
        };
        if !self.session && !self.allows(tool) {
            self.stop = Some(Stop::Denied(tool.clone()));
            return false;
        }
        // Reject the batch before an earlier sibling can change the volume.
        if tool == "js.exec"
            && let Err(error) = self.view.js.child_input(input)
        {
            self.stop = Some(match error {
                HostError::Denied => Stop::Denied(tool.clone()),
                _ => Stop::Invalid,
            });
            return false;
        }
        if self.reserve(input).is_err() {
            self.stop = Some(Stop::Limited(Limit::Operations));
            return false;
        }
        true
    }

    pub(crate) fn dispatch(&self, name: &str, id: u32, input: &Value) -> crate::run::Dispatched {
        if !self.allows(name) {
            let message = format!("Unknown tool: {name}");
            return Box::pin(std::future::ready(Err(message.into())));
        }
        let action = self.action(name, id, input.clone());
        Box::pin(async move {
            // A guest reads a denial by name. Other host errors can carry private detail.
            let reply = action.await.map_err(|error| match error {
                HostError::Action(reason) => reason,
                HostError::Denied => "Denied".into(),
                _ => "Tool failed".into(),
            })?;
            match reply {
                Reply::Wire(raw) => Ok(raw),
                Reply::Json(value) => {
                    serde_json::value::to_raw_value(&value).map_err(|_| "limit".into())
                }
            }
        })
    }

    fn action(
        &self,
        name: &str,
        id: u32,
        input: Value,
    ) -> impl Future<Output = Result<Reply, HostError>> + Send + use<> {
        let budget = Arc::clone(&self.budget);
        let view = Arc::clone(&self.view);
        let forwarded = Arc::clone(&self.forwarded);
        let name = name.to_owned();
        async move {
            let value = if let Some(handler) = view.js.shared.actions.get(&name) {
                match Pending::call(&view, handler, id, input).await? {
                    Ok(value) => Reply::Json(value),
                    Err(reason) => {
                        budget.charge(
                            u32::try_from(reason.0.len()).map_err(|_| HostError::Limit)?,
                            false,
                        )?;
                        return Err(HostError::Action(reason));
                    }
                }
            } else if name == "js.exec" {
                let child = view.js.child_input(&input)?;
                // Forward the child's messages to the run that dispatched it, in order.
                let fresh = Fresh {
                    inputs: child.inputs,
                    on_event: Some(Box::new(move |event: &crate::Event| {
                        if matches!(event, crate::Event::Message { .. }) {
                            forwarded
                                .lock()
                                .unwrap_or_else(PoisonError::into_inner)
                                .push(event.clone());
                        }
                    })),
                    run: None,
                };
                match view.js.drive(child.source, child.grants, fresh, None).await {
                    Err(RunError::Host(error)) => return Err(error),
                    result => Reply::Wire(wire(&result).ok_or(HostError::Unsupported)??),
                }
            } else if let Some(transport) = view.js.shared.network.clone()
                && name == "net.fetch"
            {
                let allow = view.capabilities().net.clone();
                let record = budget.receipts(&view.js.shared);
                Reply::Json(crate::net::fetch(transport, allow, input, record).await?)
            } else {
                Reply::Json(view.fs.action(&name, &input)?)
            };
            budget.charge(
                match &value {
                    Reply::Json(json) => Budget::length(json)?,
                    Reply::Wire(raw) => Budget::size(raw.get())?,
                },
                false,
            )?;
            Ok(value)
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
        let mut child = view.scope(Scope::default())?;
        // A handler's file operations share the run's 256 calls, as nested actions do.
        if let Some(budget) = view.js.grants.budget.clone() {
            let depth = view.js.grants.depth;
            child.fs.meter = Some(Arc::new(move || {
                if depth > 16 {
                    return Err(HostError::Limit);
                }
                budget.charge(0, true).map(|_calls| ())
            }));
        }
        let child = Arc::new(child);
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
