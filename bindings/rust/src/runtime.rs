//! Scoped JavaScript and private files on the runtime core. Dropping the owner closes its
//! views. The core owns every grant, budget and rule, and this module translates.
pub mod files;
pub use crate::native::Store;
use crate::{
    ActionError, Error, Run, RunError, Value,
    native::{Handle, Host, Job, Owner},
    run::{self, Stop},
};
use serde::de::DeserializeOwned;
use std::{
    collections::BTreeMap, fmt, future::Future, ops::Deref, pin::Pin, sync::Arc, task::Waker,
};

/// Register each tool once. A custom tool groups its actions under one grant.
pub struct Tool(ToolKind);

type Handler = Box<dyn Fn(Invocation, Value) -> crate::run::ActionFuture + Send + Sync>;

/// The caller's authority, without owner operations.
pub struct Invocation {
    /// Call identifier from the interpreter or native dispatcher.
    pub id: u32,
    /// The stable operation ID: the run's ID, the call number of each enclosing call from the
    /// root, then this call's number, joined by `/`. A replay, a restored checkpoint and a
    /// takeover issue the same ID, so an effect keyed by it runs once. Empty for a direct host
    /// call.
    pub operation_id: String,
    /// A scoped view that expires when the handler returns or its future drops.
    pub runtime: Arc<View>,
}

/// A synchronous action takes only its input and returns at once.
pub(crate) type SyncHandler = Arc<dyn Fn(Value) -> Result<Value, ActionError> + Send + Sync>;

/// An action's name, description and input schema, which [`View::declarations`] renders.
#[derive(Clone, Default, serde::Serialize)]
struct Declared {
    name: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    description: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    schema: Option<String>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    sync: bool,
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
    Python,
    Search,
    Shell,
    Filesystem(FsOptions),
}

/// Register the private filesystem. Use [`Runtime::create_lite`] to omit JavaScript.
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
    /// Backends by absolute guest path, beside the private `/work` tree. A path reaches the
    /// mount whose path is its longest whole-segment prefix, so `/repo` never serves `/repo2`.
    /// A rename across mounts fails with [`HostError::CrossDevice`], and removing or moving
    /// a mount point with [`HostError::Busy`]. Creation rejects `mounts` with `backend` or a
    /// store as [`HostError::Unsupported`].
    pub mounts: Vec<(String, Arc<dyn files::backend::Backend>)>,
}

impl From<FsOptions> for Tool {
    fn from(options: FsOptions) -> Self {
        Self(ToolKind::Filesystem(options))
    }
}

/// Install the shell and its utilities, such as `sort`, `grep`, `sed`, `awk` and `jq`. A
/// script reaches files with `fs` in its view, runs `python3` with Python installed, calls a
/// custom tool by its name, as `market.price ACME`, and fetches with `curl` under a network
/// tool. With a store, a script's edits commit in one swap before its result or wait reaches
/// the host.
#[must_use]
pub fn sh() -> Tool {
    Tool(ToolKind::Shell)
}

/// Install Python. `open` and `os` reach files with `fs` in its view, through the files the
/// host, JavaScript and the shell see. A source calls a custom tool as
/// `tools.market.price("ACME")` and fetches with `urllib.request` under a network tool. Guests
/// run it through `tools.py.exec`. With a store, a source's edits commit as the shell's do.
#[must_use]
pub fn python() -> Tool {
    Tool(ToolKind::Python)
}

/// Give guests `search`, which ranks the custom tool actions of a run's view for a query by
/// their names, descriptions and parameter names. A harness can declare a few tools to its
/// model and let scripts find the rest. A custom tool named `search` beside it fails creation as
/// [`HostError::Unsupported`].
#[must_use]
pub fn search() -> Tool {
    Tool(ToolKind::Search)
}

/// Let guests reach the hosts in `permissions.net` through `transport`: JavaScript's `fetch`,
/// the shell's `curl` and Python's `urllib.request`. The runtime checks each hop, including
/// every redirect, before the transport sees it, and follows at most five redirects. `fetch`
/// needs the `web` feature. A host grant without this tool fails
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
    /// Report whether this build links the library, as the core's image reports it. The
    /// `web`, `node` and `intl` features select the one image a native build holds.
    #[must_use]
    pub fn linked(self) -> bool {
        crate::native::libraries()
            .iter()
            .any(|name| name == self.name())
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
    /// A setup image from [`crate::image::build`] that every cell starts from. Creation
    /// returns [`HostError::InvalidImage`] for an image another build wrote.
    pub image: Option<Arc<[u8]>>,
    /// Intl locale files beyond English, or [`Locales::builtin`] for every locale the core
    /// embeds. A locale without a file formats in English.
    pub locales: Locales,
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
            locales: Locales::default(),
            limits: crate::Limits::default(),
            storage_bytes: None,
        }
    }
}

/// Intl locale files for a JavaScript tool: files keyed by tag (`src/intl/data/<tag>.zint`),
/// or every locale the native core embeds. Build files from a map, an array of pairs or an
/// iterator. Creation returns [`HostError::InvalidLocale`] for a damaged file, a file of
/// another tag than its key or a repeated tag. Snapshots bind each tag and SHA-256, so a
/// restore with other, missing or extra files returns [`crate::Error::StaleSnapshot`] with
/// its [`crate::Refusal`]. A build without Intl binds the files but formats nothing with them.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Locales {
    files: BTreeMap<String, Arc<[u8]>>,
    builtin: bool,
}

impl Locales {
    /// Every locale the native core embeds, all 59 files of `src/intl/data`. The core reads
    /// them in place, with no copy across the boundary and no SHA-256 at creation, and binds
    /// each tag and SHA-256 into snapshots as supplying the same files does. A snapshot taken
    /// with them restores in a TypeScript runtime given those 59 files, which the Wasm core
    /// needs, since it embeds English alone.
    #[must_use]
    pub fn builtin() -> Self {
        Self {
            files: BTreeMap::new(),
            builtin: true,
        }
    }

    /// The supplied files by tag, empty for [`Locales::builtin`].
    #[must_use]
    pub fn files(&self) -> &BTreeMap<String, Arc<[u8]>> {
        &self.files
    }

    /// Whether these are the core's embedded locales.
    #[must_use]
    pub fn is_builtin(&self) -> bool {
        self.builtin
    }
}

impl From<BTreeMap<String, Arc<[u8]>>> for Locales {
    fn from(files: BTreeMap<String, Arc<[u8]>>) -> Self {
        Self {
            files,
            builtin: false,
        }
    }
}

impl<const N: usize> From<[(String, Arc<[u8]>); N]> for Locales {
    fn from(files: [(String, Arc<[u8]>); N]) -> Self {
        BTreeMap::from(files).into()
    }
}

impl FromIterator<(String, Arc<[u8]>)> for Locales {
    fn from_iter<I: IntoIterator<Item = (String, Arc<[u8]>)>>(files: I) -> Self {
        files.into_iter().collect::<BTreeMap<_, _>>().into()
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
            sync: true,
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
    /// Positive fuel units including setup. A runtime defaults to 100 million and grants at
    /// most ten billion. Manual cells and sessions need at least 20,000 and round down to
    /// multiples of 10,000.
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
    /// Name this run. Every operation ID of its calls starts with it. On a runtime with a
    /// store, each `fetch` hop is saved under the name, the order of the run's `fetch` calls
    /// and the hop. A rerun with the same name returns saved replies. A hop sent without a
    /// saved reply refuses as `Uncertain` and never goes out again. Defaults to 16 random hex
    /// digits, or to an ID under the calling action's operation ID.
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
    /// A rename or link names two mounts.
    CrossDevice,
    /// A mount point, or a directory above one, cannot move or go.
    Busy,
    /// A backend still owes the answers this call needs after 64 retries, or a synchronous
    /// guest call needs an answer a backend has not given yet.
    Pending,
    /// Zero, too small or expanded resource limit.
    Limit,
    /// Malformed shell source.
    Syntax,
    /// Invalid registration.
    Unsupported,
    /// The setup image belongs to another build or library, or its bytes are damaged.
    InvalidImage,
    /// A locale file is damaged, names another tag than its key, or repeats a tag.
    InvalidLocale,
    /// Image setup failed. The text holds the setup error's name and message, for example
    /// `ClockDuringSetup: ...`.
    ImageSetup(String),
    /// A live mount's worker refused: the ID names another request, or the revision is stale.
    Conflict,
    /// A newer claim of the live mount fenced this session.
    Fenced,
    /// A live mount's worker cannot answer now.
    Unavailable,
    /// A live mount request or reply is malformed.
    Invalid,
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

impl Library {
    const fn name(self) -> &'static str {
        match self {
            Self::Esnext => "esnext",
            Self::EsnextIntl => "esnext.intl",
            Self::EsnextTemporal => "esnext.temporal",
            Self::Node => "node",
            Self::Web => "web",
        }
    }
}

fn permissions(value: &files::Permissions) -> Value {
    let mut fields = serde_json::Map::new();
    for (name, list) in [
        ("read", &value.read),
        ("write", &value.write),
        ("env", &value.env),
        ("net", &value.net),
    ] {
        if let Some(list) = list {
            fields.insert(name.into(), list.clone().into());
        }
    }
    Value::Object(fields)
}

fn limits(value: Limits) -> Value {
    let mut fields = serde_json::Map::new();
    if let Some(fuel) = value.fuel {
        fields.insert("fuel".into(), fuel.into());
    }
    if let Some(memory) = value.memory_bytes {
        fields.insert("memoryBytes".into(), memory.into());
    }
    Value::Object(fields)
}

/// Cell limits in the core's form. A field left `None` inherits the tool's, and the core
/// holds the defaults.
pub(crate) fn cell_limits(value: crate::Limits) -> Value {
    let mut fields = serde_json::Map::new();
    if let Some(bytes) = value.memory_bytes {
        fields.insert("memoryBytes".into(), bytes.into());
    }
    if let Some(checks) = value.max_checks {
        fields.insert("maxChecks".into(), checks.into());
    }
    if let Some(fuel) = value.slice {
        fields.insert("slice".into(), fuel.into());
    }
    Value::Object(fields)
}

/// Byte handles in the core's form: base64 by name.
pub(crate) fn handles(bytes: &crate::Bytes) -> Value {
    bytes
        .iter()
        .map(|(name, data)| (name.clone(), Value::from(crate::base64(data))))
        .collect::<serde_json::Map<_, _>>()
        .into()
}

/// The parts of `Create` that stay on the Rust side.
struct Installed {
    tools: Vec<Value>,
    actions: BTreeMap<String, Handler>,
    sync: BTreeMap<String, SyncHandler>,
    /// The fs tool's `backend`, or its mounts in order.
    backends: Vec<Arc<dyn files::backend::Backend>>,
    /// Whether a backend is a GitHub repository, which an async create prepares.
    repositories: bool,
    network: Option<crate::net::Transport>,
}

fn install(tools: Vec<Tool>) -> Result<Installed, HostError> {
    let mut out = Installed {
        tools: Vec::new(),
        actions: BTreeMap::new(),
        sync: BTreeMap::new(),
        backends: Vec::new(),
        repositories: false,
        network: None,
    };
    for Tool(tool) in tools {
        let json = match tool {
            ToolKind::Invalid => return Err(HostError::Unsupported),
            ToolKind::Custom(name, handlers, sync, declared) => {
                // The core refuses a tool whose actions mix both kinds.
                for (action, handler) in sync {
                    out.sync.insert(format!("{name}.{action}"), handler);
                }
                for (action, handler) in handlers {
                    out.actions.insert(format!("{name}.{action}"), handler);
                }
                serde_json::json!({
                    "type": "tool", "name": name, "actions": declared,
                })
            }
            ToolKind::JavaScript(options) => {
                let mut fields = serde_json::json!({
                    "type": "javascript",
                    "typescript": options.typescript,
                    "lib": options.lib.iter().map(|lib| lib.name()).collect::<Vec<_>>(),
                    "limits": cell_limits(options.limits),
                });
                if let Some(image) = &options.image {
                    crate::set(&mut fields, "image", crate::base64(image));
                }
                if options.locales.builtin {
                    // The core reads a lone entry tagged `*` as its built-in locales.
                    let builtin = serde_json::json!([{ "tag": "*", "data": "" }]);
                    crate::set(&mut fields, "locales", builtin);
                } else if !options.locales.files.is_empty() {
                    let locales: Vec<Value> = options
                        .locales
                        .files
                        .iter()
                        .map(|(tag, data)| {
                            serde_json::json!({ "tag": tag, "data": crate::base64(data) })
                        })
                        .collect();
                    crate::set(&mut fields, "locales", locales);
                }
                if let Some(bytes) = options.storage_bytes {
                    crate::set(&mut fields, "storageBytes", bytes);
                }
                fields
            }
            ToolKind::Network(transport) => {
                out.network = Some(transport);
                serde_json::json!({ "type": "network" })
            }
            ToolKind::Python => serde_json::json!({ "type": "py" }),
            ToolKind::Search => serde_json::json!({ "type": "search" }),
            ToolKind::Shell => serde_json::json!({ "type": "sh" }),
            ToolKind::Filesystem(options) => {
                let backend = options.backend.is_some();
                let paths: Vec<String> = options
                    .mounts
                    .iter()
                    .map(|(path, _)| path.clone())
                    .collect();
                let given: Vec<Arc<dyn files::backend::Backend>> = match options.backend {
                    Some(backend) => vec![backend],
                    None => options
                        .mounts
                        .into_iter()
                        .map(|(_, backend)| backend)
                        .collect(),
                };
                // A read-only backend shows through an overlay that keeps the edits.
                let read_only: Vec<usize> = given
                    .iter()
                    .enumerate()
                    .filter(|(_, backend)| backend.read_only() && backend.live().is_none())
                    .map(|(place, _)| place)
                    .collect();
                // A live mount's worker answers only the claim's calls. Each takes four binding
                // parts and its cap.
                let mut live = Vec::new();
                let mut live_bindings = Vec::new();
                let mut live_bytes = Vec::new();
                for (place, backend) in given.iter().enumerate() {
                    if let Some(found) = backend.live() {
                        live.push(place);
                        // Four empty parts name a mount without a binding.
                        live_bindings.extend(found.binding.as_ref().map_or_else(
                            || [String::new(), String::new(), String::new(), String::new()],
                            |binding| {
                                [
                                    binding.tenant.clone(),
                                    binding.provider.clone(),
                                    binding.workspace.clone(),
                                    binding.incarnation.clone(),
                                ]
                            },
                        ));
                        live_bytes.push(found.max_bytes);
                    }
                }
                // The core serves each repository itself, and the host only fetches for it.
                let github: Vec<Value> = given
                    .iter()
                    .enumerate()
                    .filter_map(|(place, backend)| {
                        let found = backend.repository()?;
                        let reference = if found.reference.is_empty() {
                            "HEAD".to_owned()
                        } else {
                            found.reference
                        };
                        let mut entry = serde_json::json!({
                            "place": place,
                            "owner": found.owner,
                            "repo": found.repo,
                            "ref": reference,
                            "preload": found.preload,
                            "history": found.history,
                        });
                        if let Some(token) = found.token {
                            crate::set(&mut entry, "token", token);
                        }
                        Some(entry)
                    })
                    .collect();
                out.repositories |= !github.is_empty();
                let mut fields = serde_json::json!({
                    "type": "fs",
                    "backend": backend,
                    "mounts": paths,
                    "readOnly": read_only,
                    "github": github,
                    "live": live,
                    "liveBindings": live_bindings,
                    "liveBytes": live_bytes,
                });
                out.backends.extend(given);
                if let Some(root) = options.root {
                    crate::set(&mut fields, "root", root);
                }
                fields
            }
        };
        out.tools.push(json);
    }
    Ok(out)
}

/// What a runtime's views share: the core owner, the handlers it dispatches and the wakers of
/// the drives waiting on host work.
pub(crate) struct Shared {
    pub(crate) owner: Arc<Owner>,
    actions: BTreeMap<String, Handler>,
    network: Option<crate::net::Transport>,
}

impl Shared {
    pub(crate) fn generation(&self) -> u64 {
        self.owner.generation()
    }

    /// Register a waiting drive's waker, then return the generation it saw.
    pub(crate) fn watch(&self, waker: &Waker) -> u64 {
        self.owner.watch(waker)
    }

    fn wake(&self) {
        self.owner.wake();
    }

    pub(crate) const fn transport(&self) -> Option<&crate::net::Transport> {
        self.network.as_ref()
    }

    /// Run an action and reply with `{"value":...}` or `{"message":...}`.
    pub(crate) fn run(
        &self,
        name: &str,
        invocation: Invocation,
        input: Value,
    ) -> Pin<Box<dyn Future<Output = String> + Send>> {
        let Some(handler) = self.actions.get(name) else {
            return Box::pin(std::future::ready("{\"failed\":true}".to_owned()));
        };
        let future = handler(invocation, input);
        Box::pin(async move {
            match future.await {
                Ok(value) => serde_json::json!({ "value": value }).to_string(),
                Err(error) => serde_json::json!({ "message": error.0 }).to_string(),
            }
        })
    }
}

impl Invocation {
    // Adopts the view of a tool work item. Returns the action's name and input with it.
    pub(crate) fn adopt(
        item: &Value,
        shared: &Arc<Shared>,
        owner: &Arc<Owner>,
    ) -> Option<(String, Self, Value)> {
        let handle = Handle::adopt(owner, item.get("view")?.as_u64()?)?;
        let name = item.get("name")?.as_str()?.to_owned();
        let id = u32::try_from(item.get("id")?.as_u64()?).ok()?;
        let input = item.get("input").cloned().unwrap_or_default();
        let operation_id = item
            .get("operationId")
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned();
        let runtime = Arc::new(View::new(handle, Arc::clone(shared)));
        Some((
            name,
            Self {
                id,
                operation_id,
                runtime,
            },
            input,
        ))
    }
}

/// Runtime owner. Views share its tools and lifetime.
pub struct Runtime {
    /// The selected machine name, absent without a store.
    pub id: Option<String>,
    /// The owner can also drive cells and persistent sessions.
    pub js: JavaScript,
}

/// The owner's network receipts. A hop is claimed before it leaves and saved when its reply
/// lands, so a rerun of a named run never sends it twice. A hop whose owner died between the
/// two stays uncertain until the host settles it from the provider's own records.
pub struct Net<'a> {
    handle: &'a Handle,
}

/// A hop whose reply an earlier owner lost.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub struct Uncertain {
    /// The stable effect ID: hex SHA-256 of the run name, fetch call and hop.
    pub id: String,
    /// The run name. Receipts an older SDK wrote lack it and the fields below.
    pub run: Option<String>,
    /// The fetch call's position in the run, from 0.
    pub sequence: Option<u32>,
    /// The fetch call's hop: 0 for the request, then one per redirect.
    pub hop: Option<u8>,
    /// The URL of the hop.
    pub url: Option<String>,
    /// The generation of the owner that claimed it. Each takeover raises it by one.
    pub generation: u64,
}

/// A provider's reply, as [`Net::reconcile`] takes it. A redirect carries its location.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Reply {
    /// The HTTP status.
    pub status: u16,
    /// At most 1 MiB.
    pub body: Vec<u8>,
    /// The redirect target.
    pub location: Option<String>,
}

impl Net<'_> {
    /// List the hops whose reply an owner lost before a newer owner took over. The live
    /// owner's own claims are absent, since they may still finish.
    ///
    /// # Errors
    /// Returns [`HostError::Unsupported`] without a store and the `net` tool.
    pub fn uncertain(&self) -> Result<Vec<Uncertain>, HostError> {
        let bytes = self.handle.net("uncertain", "")?;
        serde_json::from_slice(&bytes).map_err(|_| HostError::Corrupt)
    }

    /// Settle one uncertain hop: pass the provider's reply, or `None` when the request never
    /// reached it, so the next run may send it.
    ///
    /// # Errors
    /// Returns [`HostError::NotFound`] for an unknown hop, [`HostError::AlreadyExists`] for a
    /// settled one and [`HostError::Denied`] for a hop this owner claimed.
    pub fn reconcile(&self, id: &str, reply: Option<&Reply>) -> Result<(), HostError> {
        let reply = reply.map(|reply| {
            let mut json = serde_json::json!({
                "status": reply.status,
                "body": crate::base64(&reply.body),
            });
            if let Some(location) = &reply.location {
                crate::set(&mut json, "location", location.clone());
            }
            json
        });
        let input = serde_json::json!({ "id": id, "reply": reply });
        self.handle.net("reconcile", &input.to_string())?;
        Ok(())
    }
}

/// The machine's JavaScript tool. Views only borrow its isolated execution API.
pub struct JavaScript {
    pub(crate) view: View,
}

impl Deref for JavaScript {
    type Target = Scoped;
    fn deref(&self) -> &Scoped {
        &self.view.js
    }
}

impl Runtime {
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
        Self::install(options, false, false)
    }

    /// Claim private files and edit receipts from a store. JavaScript starts fresh.
    ///
    /// # Errors
    /// Returns [`HostError::NotFound`] without a stored machine, and the errors of
    /// [`Self::create`].
    pub fn restore(options: Create) -> Result<Self, HostError> {
        Self::install(options, true, false)
    }

    /// Install only the registered tools, without the default JavaScript and files.
    ///
    /// # Errors
    /// Rejects invalid registrations and ceilings.
    pub fn create_lite(options: Create) -> Result<Self, HostError> {
        Self::install(options, false, true)
    }

    /// Claim private files and edit receipts with only the registered tools.
    ///
    /// # Errors
    /// Returns the errors of [`Self::restore`].
    pub fn restore_lite(options: Create) -> Result<Self, HostError> {
        Self::install(options, true, true)
    }

    /// [`Self::create`], then prepare each GitHub repository: pin its commit, load its file
    /// list and load its preloaded files, awaiting a backend that answers later.
    ///
    /// # Errors
    /// Returns the errors of [`Self::create`] and the repository's refusal, such as
    /// [`HostError::NotFound`] for a missing repository.
    pub async fn create_async(options: Create) -> Result<Self, HostError> {
        Self::prepared(options, false, false).await
    }

    /// [`Self::restore`], then prepare each GitHub repository as [`Self::create_async`] does.
    ///
    /// # Errors
    /// Returns the errors of [`Self::restore`] and [`Self::create_async`].
    pub async fn restore_async(options: Create) -> Result<Self, HostError> {
        Self::prepared(options, true, false).await
    }

    /// [`Self::create_lite`], then prepare each GitHub repository as [`Self::create_async`]
    /// does.
    ///
    /// # Errors
    /// Returns the errors of [`Self::create_lite`] and [`Self::create_async`].
    pub async fn create_lite_async(options: Create) -> Result<Self, HostError> {
        Self::prepared(options, false, true).await
    }

    /// [`Self::restore_lite`], then prepare each GitHub repository as
    /// [`Self::create_async`] does.
    ///
    /// # Errors
    /// Returns the errors of [`Self::restore_lite`] and [`Self::create_async`].
    pub async fn restore_lite_async(options: Create) -> Result<Self, HostError> {
        Self::prepared(options, true, true).await
    }

    // A synchronous open already prepared every repository whose backend answers at once.
    async fn prepared(options: Create, restore: bool, lite: bool) -> Result<Self, HostError> {
        let (runtime, repositories) = Self::open(options, restore, lite)?;
        if repositories {
            runtime.fs.prepare().await?;
        }
        Ok(runtime)
    }

    fn install(options: Create, restore: bool, lite: bool) -> Result<Self, HostError> {
        Self::open(options, restore, lite).map(|(runtime, _)| runtime)
    }

    fn open(options: Create, restore: bool, lite: bool) -> Result<(Self, bool), HostError> {
        let installed = install(options.tools)?;
        let repositories = installed.repositories;
        let mut json = serde_json::json!({
            "tools": installed.tools,
            "files": options.files.iter().enumerate().map(|(slot, (path, _))| {
                serde_json::json!({ "path": path, "slot": slot })
            }).collect::<Vec<_>>(),
            "limits": limits(options.limits),
            "env": options.env.iter().map(|(name, value)| {
                serde_json::json!({ "name": name, "value": value })
            }).collect::<Vec<_>>(),
            "lite": lite,
            "restore": restore,
        });
        if let Some(cwd) = &options.cwd {
            crate::set(&mut json, "cwd", cwd.clone());
        }
        if let Some(value) = &options.permissions {
            crate::set(&mut json, "permissions", permissions(value));
        }
        if let Some(id) = &options.id {
            crate::set(&mut json, "id", id.clone());
        }
        let host = Host::new(
            options.clock,
            options.random,
            installed.sync,
            installed.backends,
        );
        let files: Vec<&[u8]> = options
            .files
            .iter()
            .map(|(_, data)| data.as_slice())
            .collect();
        let owner = Owner::open(&json.to_string(), &files, host, options.store)?;
        let shared = Arc::new(Shared {
            owner: Arc::clone(&owner),
            actions: installed.actions,
            network: installed.network,
        });
        let view = View::new(Handle::owner(&owner), shared);
        let runtime = Self {
            id: view.handle.id(),
            js: JavaScript { view },
        };
        Ok((runtime, repositories))
    }

    /// The owner's network receipts of named runs. Only the owner holds them.
    pub fn net(&self) -> Net<'_> {
        Net {
            handle: &self.js.view.handle,
        }
    }

    /// Invalidate every view and wake all pending runs.
    pub fn close(&self) {
        self.js.view.shared.owner.close();
        self.js.view.shared.wake();
    }
}

impl Deref for Runtime {
    type Target = View;
    fn deref(&self) -> &View {
        &self.js.view
    }
}

impl Drop for Runtime {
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
    /// Python, when the view grants `py`.
    pub py: Python,
    /// The shell, when the view grants `sh`.
    pub sh: Shell,
    capabilities: Capabilities,
    pub(crate) shared: Arc<Shared>,
    pub(crate) handle: Arc<Handle>,
}

/// One script's exit status and output.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShellResult {
    /// The last command's status.
    pub exit_code: u8,
    /// Standard output.
    pub stdout: String,
    /// Standard error.
    pub stderr: String,
}

/// Inputs for a manual shell or Python cell.
#[derive(Debug, Default)]
pub struct ScriptOptions {
    /// Arguments after the source, including the shell's `$0`.
    pub argv: Vec<String>,
    /// Standard input for the script.
    pub stdin: String,
    /// Shell commands that go to the host as `sh.command`, though the runtime provides them,
    /// such as `grep`. At most 64. A script still finds its own functions, a builtin such as
    /// `echo`, and `sh` first. Python refuses them with [`HostError::Unsupported`].
    pub host_commands: Vec<String>,
    /// Record tool replies and file observations for replay.
    pub deterministic: Option<crate::Deterministic>,
    /// Replies to replay before the first wait.
    pub answers: Vec<crate::Answer>,
    /// Names the run, as for [`crate::SpawnOptions::id`].
    pub id: Option<String>,
}

impl ScriptOptions {
    fn json(self, language: &str) -> String {
        let seed = self.deterministic.map(|d| {
            serde_json::json!({
                "seed": d.seed, "startedAt": d.started_at,
            })
        });
        serde_json::json!({
            "language": language, "argv": self.argv, "stdin": self.stdin,
            "hostCommands": self.host_commands, "deterministic": seed, "answers": self.answers,
            "id": self.id,
        })
        .to_string()
    }
}

/// How the script [`Shell::inspect_with`] reports on runs.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Inspect {
    /// Whether [`Shell::exec`] runs the script, where an unknown command ends with status 127.
    /// The verdicts are the same either way.
    pub exec: bool,
    /// The commands [`ScriptOptions::host_commands`] lists for the run, which report as
    /// [`CommandKind::Unknown`]. With `exec`, a list is [`HostError::Unsupported`].
    pub host_commands: Vec<String>,
}

/// What [`Shell::inspect`] reports of a script.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub struct Inspection {
    /// False when a syntax error ends the script before its end.
    pub complete: bool,
    /// Whether the whole script can run here: it parses, no command is dynamic or unknown,
    /// every utility takes its arguments, and the grants allow every path and URL.
    pub runnable: bool,
    /// Where parsing stops, or `None`.
    pub syntax: Option<SyntaxStop>,
    /// The commands the script can run, in source order.
    pub commands: Vec<InspectedCommand>,
}

/// Where a script stops parsing, with the token bash names.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub struct SyntaxStop {
    /// The line of the token.
    pub line: u32,
    /// The token.
    pub token: String,
}

/// One command a script can run.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub struct InspectedCommand {
    /// The line the command starts on.
    pub line: u32,
    /// The command name, or `None` when it comes from an expansion.
    pub name: Option<String>,
    /// The arguments after quote removal, or `None` when any word expands.
    pub argv: Option<Vec<String>>,
    /// What runs the command.
    pub kind: CommandKind,
    /// Why the command is [`CommandKind::Dynamic`].
    pub reason: Option<DynamicReason>,
    /// Whether the utility takes its arguments, or `None` when no utility checks them.
    pub options: Option<bool>,
    /// Each file a redirection opens, with the grants' verdict.
    pub paths: Vec<PathCheck>,
    /// Each URL among the static arguments, with the network grant's verdict.
    pub urls: Vec<UrlCheck>,
}

/// What runs a command.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CommandKind {
    /// A shell builtin.
    Builtin,
    /// A function of the script.
    Function,
    /// A utility the shell provides, or Python on a view that grants it.
    Utility,
    /// A tool the host registered.
    Tool,
    /// The host: `spawn` sends it as `sh.command`, and `exec` ends it with status 127.
    Unknown,
    /// Only a run can resolve it. `reason` says why.
    Dynamic,
    /// Redirections and assignments alone.
    Redirection,
}

/// Why a command is [`CommandKind::Dynamic`].
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum DynamicReason {
    /// The name comes from an expansion, a pattern or a substitution.
    Expansion,
    /// A function of that name may or may not exist when the command runs.
    Function,
    /// Alias expansion may replace the name.
    Alias,
    /// A file on the volume runs, whose commands inspection does not read.
    Script,
    /// The name is a path that names no utility.
    Path,
    /// The working directory is unknown.
    Directory,
    /// An earlier command may create the file the name resolves to.
    Files,
    /// PATH, `hash` or `enable` changed how the name resolves.
    Search,
    /// `eval`, `source` or `.` runs text inspection does not read.
    Eval,
    /// The command runs another command, such as `env`, `xargs` or `trap`.
    Nested,
    /// POSIX mode changes the order of lookup and turns on aliases.
    Posix,
    /// A substitution's text does not parse.
    Syntax,
}

/// A file a redirection opens.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub struct PathCheck {
    /// The path, resolved when no word expands.
    pub path: String,
    /// `"read"` or `"write"`.
    pub access: String,
    /// Whether the grants allow it, or `None` when the path expands.
    pub allowed: Option<bool>,
}

/// A URL among a command's static arguments.
#[derive(Clone, Debug, PartialEq, Eq, serde::Deserialize)]
pub struct UrlCheck {
    /// The URL.
    pub url: String,
    /// Whether the network grant names its host.
    pub allowed: bool,
}

/// The shell of one view.
pub struct Shell {
    handle: Arc<Handle>,
    shared: Arc<Shared>,
}

impl Shell {
    /// Run until a command needs a host reply.
    ///
    /// # Errors
    /// Returns a core error on refusal or allocation failure.
    pub fn spawn(&self, source: &str) -> Result<crate::Cell, Error> {
        self.spawn_with(source, ScriptOptions::default())
    }

    /// Start a script with explicit inputs and replay options.
    ///
    /// # Errors
    /// Returns a core error on refusal, divergence or allocation failure.
    pub fn spawn_with(&self, source: &str, options: ScriptOptions) -> Result<crate::Cell, Error> {
        let job = self.handle.spawn(source, &options.json("sh"))?;
        crate::Cell::new(job, Arc::clone(&self.shared))
    }

    /// Resume the saved shell wait without running commands.
    ///
    /// # Errors
    /// Returns a core error for damaged or stale checkpoints.
    pub fn restore_checkpoint(
        &self,
        bytes: &[u8],
        replies: &[crate::Reply],
    ) -> Result<crate::Cell, Error> {
        let job = self.handle.restore_checkpoint("sh", bytes, replies)?;
        crate::Cell::new(job, Arc::clone(&self.shared))
    }

    /// Report each command `source` can run on the view, without running any, through the
    /// parser that runs it, with the verdicts of [`Shell::spawn`].
    ///
    /// # Errors
    /// Returns [`HostError::Denied`] without `sh` in the view and [`HostError::Closed`]
    /// after close.
    pub fn inspect(&self, source: &str) -> Result<Inspection, HostError> {
        self.inspect_with(source, Inspect::default())
    }

    /// Report as [`Shell::inspect`] does, for a run with `options`.
    ///
    /// # Errors
    /// Returns [`HostError::Denied`] without `sh` in the view, [`HostError::Closed`] after
    /// close and [`HostError::Unsupported`] for more than 64 host commands or any with `exec`.
    pub fn inspect_with(&self, source: &str, options: Inspect) -> Result<Inspection, HostError> {
        let Inspect {
            exec,
            host_commands,
        } = options;
        let options = serde_json::json!({ "exec": exec, "hostCommands": host_commands });
        let text = self.handle.sh_inspect(source, &options.to_string())?;
        serde_json::from_slice(&text).map_err(|_| HostError::Unsupported)
    }

    /// Run one script on the view's files. The shell runs its utilities in the runtime, calls a
    /// custom tool by its name, as `market.price ACME`, and fetches with `curl`.
    ///
    /// # Errors
    /// Returns [`HostError::Denied`] without `sh` in the view, [`HostError::Syntax`] for
    /// malformed source and [`HostError::Closed`] after close.
    pub async fn exec(&self, source: &str) -> Result<ShellResult, HostError> {
        let result = finish(&self.handle.sh(source).await?, &self.shared).await?;
        Ok(ShellResult {
            exit_code: result
                .get("exitCode")
                .and_then(Value::as_u64)
                .and_then(|code| u8::try_from(code).ok())
                .unwrap_or(u8::MAX),
            stdout: result
                .get("stdout")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .into(),
            stderr: result
                .get("stderr")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .into(),
        })
    }
}

/// One Python run's exit status and output.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PythonResult {
    /// 0 at the end of the source, 1 after an uncaught exception, or the code of `sys.exit`.
    pub exit_code: u8,
    /// Standard output.
    pub stdout: String,
    /// Standard error, with the traceback of an uncaught exception.
    pub stderr: String,
}

/// The inputs of one Python run.
#[derive(Clone, Debug, Default)]
pub struct PythonOptions {
    stdin: String,
    argv: Vec<String>,
}

impl PythonOptions {
    /// Set the text `sys.stdin` and `input()` read.
    #[must_use]
    pub fn stdin(mut self, stdin: impl Into<String>) -> Self {
        self.stdin = stdin.into();
        self
    }

    /// Set `sys.argv` after `-c`, at most 15 entries.
    #[must_use]
    pub fn argv(mut self, argv: Vec<String>) -> Self {
        self.argv = argv;
        self
    }
}

/// Python on one view.
pub struct Python {
    handle: Arc<Handle>,
    shared: Arc<Shared>,
}

impl Python {
    /// Run until a Python tool or a host module needs a reply. Before any guest code runs, a
    /// source whose imports name a module the machine lacks, such as `numpy`, yields the whole
    /// script as `py.command` with `source`, `argv`, `stdin`, `cwd` and `modules`. The reply
    /// `{status, stdout, stderr}` becomes the result. A rejection runs the source in the cell,
    /// which then raises `ModuleNotFoundError`.
    ///
    /// # Errors
    /// Returns a core error on refusal or allocation failure.
    pub fn spawn(&self, source: &str) -> Result<crate::Cell, Error> {
        self.spawn_with(source, ScriptOptions::default())
    }

    /// Start Python with explicit inputs and replay options.
    ///
    /// # Errors
    /// Returns a core error on refusal, divergence or allocation failure.
    pub fn spawn_with(&self, source: &str, options: ScriptOptions) -> Result<crate::Cell, Error> {
        let job = self.handle.spawn(source, &options.json("py"))?;
        crate::Cell::new(job, Arc::clone(&self.shared))
    }

    /// Resume the saved Python wait without running tools.
    ///
    /// # Errors
    /// Returns a core error for damaged or stale checkpoints.
    pub fn restore_checkpoint(
        &self,
        bytes: &[u8],
        replies: &[crate::Reply],
    ) -> Result<crate::Cell, Error> {
        let job = self.handle.restore_checkpoint("py", bytes, replies)?;
        crate::Cell::new(job, Arc::clone(&self.shared))
    }

    /// Run a source to its end as `python -c` runs it, with the view's file grants, fuel and
    /// memory. A path outside the grants raises `PermissionError` in the source.
    ///
    /// # Errors
    /// Returns [`HostError::Denied`] without `py` in the view, [`HostError::Limit`] when the
    /// run exhausts its fuel or memory, and [`HostError::Closed`] after close.
    pub async fn exec(
        &self,
        source: &str,
        options: &PythonOptions,
    ) -> Result<PythonResult, HostError> {
        let input = serde_json::json!({ "stdin": options.stdin, "argv": options.argv });
        let job = self.handle.py(source, &input.to_string()).await?;
        let result = finish(&job, &self.shared).await?;
        Ok(PythonResult {
            exit_code: result
                .get("exitCode")
                .and_then(Value::as_u64)
                .and_then(|code| u8::try_from(code).ok())
                .unwrap_or(u8::MAX),
            stdout: result
                .get("stdout")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .into(),
            stderr: result
                .get("stderr")
                .and_then(Value::as_str)
                .unwrap_or_default()
                .into(),
        })
    }
}

/// Runs a shell or Python job to its result. Its only work is the loads of lazy files.
async fn finish(job: &Job, shared: &Arc<Shared>) -> Result<Value, HostError> {
    match run::drive(job, shared, |_| (), None).await {
        Ok(Stop::Done(result)) => Ok(result),
        Ok(Stop::Idle) => Err(HostError::Unsupported),
        Err(RunError::Host(error)) => Err(error),
        Err(_) => Err(HostError::Closed),
    }
}

fn names(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(|item| item.as_str().map(str::to_owned))
                .collect()
        })
        .unwrap_or_default()
}

fn capabilities(json: &Value) -> Capabilities {
    let limits = json.get("limits");
    Capabilities {
        cwd: json.get("cwd").and_then(Value::as_str).map(str::to_owned),
        permissions: json
            .get("permissions")
            .filter(|value| !value.is_null())
            .map(|roots| files::Roots {
                read: names(roots.get("read")),
                write: names(roots.get("write")),
            }),
        limits: Limits {
            fuel: limits.and_then(|l| l.get("fuel")).and_then(Value::as_u64),
            memory_bytes: limits
                .and_then(|l| l.get("memoryBytes"))
                .and_then(Value::as_u64)
                .and_then(|bytes| u32::try_from(bytes).ok()),
        },
        env: names(json.get("env")),
        net: names(json.get("net")),
        languages: names(json.get("languages")),
        tools: names(json.get("tools")),
    }
}

impl View {
    pub(crate) fn new(handle: Handle, shared: Arc<Shared>) -> Self {
        let handle = Arc::new(handle);
        Self {
            fs: files::Files::new(Arc::clone(&handle)),
            js: Scoped {
                handle: Arc::clone(&handle),
                shared: Arc::clone(&shared),
            },
            py: Python {
                handle: Arc::clone(&handle),
                shared: Arc::clone(&shared),
            },
            sh: Shell {
                handle: Arc::clone(&handle),
                shared: Arc::clone(&shared),
            },
            capabilities: capabilities(&handle.capabilities()),
            shared,
            handle,
        }
    }

    /// Revoke this view and its descendants. Their pending runs stop as cancelled.
    pub fn revoke(&self) {
        self.handle.revoke();
        self.shared.wake();
    }

    /// Invoke a qualified action such as `market.price` with this view's grants.
    /// Nested actions share 256 calls, 16 levels and 64 MiB of JSON inputs and replies.
    /// The owner admits 256 simultaneous handlers until they settle or drop.
    ///
    /// # Errors
    /// Rejects missing tools, closed owners, exhausted budgets and failed actions.
    pub async fn invoke(&self, name: &str, input: Value) -> Result<Value, HostError> {
        let job = self.handle.invoke(name, &input.to_string())?;
        let result = match run::drive(&job, &self.shared, |_| (), None).await {
            Ok(Stop::Done(result)) => result,
            Ok(Stop::Idle) => return Err(HostError::Unsupported),
            Err(RunError::Host(error)) => return Err(error),
            Err(_) => return Err(HostError::Closed),
        };
        match result.get("message").and_then(Value::as_str) {
            Some(message) => Err(HostError::Action(ActionError(message.to_owned()))),
            None => Ok(result.get("value").cloned().unwrap_or_default()),
        }
    }

    /// Inspect effective grants without borrowing any handlers.
    pub const fn capabilities(&self) -> &Capabilities {
        &self.capabilities
    }

    /// Return one TypeScript declaration of the tools this view grants, for a model or for a
    /// type checker the host runs. Cells erase types and never check them. Each action declares
    /// its [`Tool::description`] and its [`Tool::schema`], and an action without a schema
    /// declares an optional `unknown` input. Every SDK shares the renderer.
    ///
    /// # Errors
    /// Returns [`HostError::Limit`] when the renderer runs out of memory.
    pub fn declarations(&self) -> Result<String, HostError> {
        self.handle.declarations()
    }

    /// Narrow this view. Each omitted list inherits, and a name outside the view widens it.
    ///
    /// # Errors
    /// Returns [`HostError::Denied`] for a widening, [`HostError::Unsupported`] for a
    /// malformed list and [`HostError::Closed`] after close or revocation.
    pub fn scope(&self, options: Scope) -> Result<Self, HostError> {
        let mut json = serde_json::json!({ "limits": limits(options.limits) });
        if let Some(cwd) = options.cwd {
            crate::set(&mut json, "cwd", cwd);
        }
        if let Some(value) = &options.permissions {
            crate::set(&mut json, "permissions", permissions(value));
        }
        if let Some(tools) = options.tools {
            crate::set(&mut json, "tools", tools);
        }
        let handle = self.handle.scope(&json.to_string())?;
        Ok(Self::new(handle, Arc::clone(&self.shared)))
    }
}

/// Fresh runs on one view.
pub struct Scoped {
    pub(crate) handle: Arc<Handle>,
    pub(crate) shared: Arc<Shared>,
}

impl Scoped {
    /// Run a fresh module with this view's grants and default inputs.
    ///
    /// # Errors
    /// Returns the guest stops of the run and [`RunError::Host`] on admission failure.
    pub async fn exec(&self, source: &str) -> Result<Run, RunError> {
        self.exec_with(source, Exec::default()).await
    }

    /// Run a fresh module with explicit inputs, narrower grants and callbacks.
    ///
    /// # Errors
    /// Returns the errors of [`Self::exec`].
    pub async fn exec_with(&self, source: &str, options: Exec<'_>) -> Result<Run, RunError> {
        let mut json = serde_json::json!({
            "bytes": handles(&options.bytes),
            "limits": limits(options.limits),
        });
        if let Some(id) = options.id {
            crate::set(&mut json, "id", id);
        }
        if let Some(context) = options.context {
            crate::set(&mut json, "context", context);
        }
        if let Some(tools) = options.tools {
            crate::set(&mut json, "tools", tools);
        }
        let job = self.handle.exec(source, &json.to_string())?;
        let mut on_event = options.on_event;
        let stop = run::drive(
            &job,
            &self.shared,
            |event| {
                if let Some(notify) = &mut on_event {
                    notify(&event);
                }
            },
            options.cancel,
        )
        .await?;
        match stop {
            Stop::Done(result) => run::outcome(&result),
            Stop::Idle => Err(RunError::Host(HostError::Driver(Error::NotPaused))),
        }
    }
}
