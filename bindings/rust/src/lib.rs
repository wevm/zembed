//! Drive JavaScript and TypeScript cells through the JavaScript tool on [`Sandbox`].
//! On bare Wasm, install `WasmHost` before starting cells and drive timers through `spawn`.
mod abi;
pub mod image;
mod listeners;
mod native;
pub mod net;
#[cfg(feature = "web")]
mod providers;
mod report;
mod run;
pub mod sandbox;
mod session;

pub use listeners::{EventKind, Subscription};
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
pub use native::WasmHost;
pub use run::{ActionError, EventHandler, ExecOptions, Run, RunError};
pub use sandbox::Sandbox;
pub use serde_json::{Value, json};
pub use session::{Session, SessionOptions, Sessions, Turn, TurnLimits, TurnOptions};
use std::{
    collections::BTreeMap,
    fmt,
    sync::{Arc, Mutex},
};

/// Replaces `Date` and `performance.now()` in every run, for example with a replay journal.
#[derive(Clone)]
pub struct Clock {
    /// Milliseconds since the Unix epoch.
    pub wall: Arc<dyn Fn() -> f64 + Send + Sync>,
    /// Milliseconds since a stable origin.
    pub monotonic: Arc<dyn Fn() -> f64 + Send + Sync>,
}

/// Replaces `Math.random()` with numbers in `[0, 1)` and fills `crypto` byte requests in every run.
#[derive(Clone)]
pub struct Random {
    /// A number in `[0, 1)`. Other values read as 0. `None` draws 53 bits from `bytes`.
    pub number: Option<Arc<dyn Fn() -> f64 + Send + Sync>>,
    /// Fill a bounded buffer with random bytes. Return false on failure.
    pub bytes: ByteSource,
}

impl Random {
    // The engine reads NaN as 0. 53 bits split as the TypeScript and Zig SDKs split them.
    pub(crate) fn draw(&self) -> f64 {
        if let Some(number) = &self.number {
            return number();
        }
        let mut buf = [0; 8];
        if !(self.bytes)(&mut buf) {
            return f64::NAN;
        }
        let (first, second) = buf.split_at(4);
        let word = |half: &[u8]| u32::from_le_bytes(half.try_into().unwrap_or_default());
        let (high, low) = (word(first) >> 5, word(second) >> 6);
        (f64::from(high) * 67_108_864.0 + f64::from(low)) / 9_007_199_254_740_992.0
    }
}

/// A source of random bytes for web crypto and Node.
pub type ByteSource = Arc<dyn Fn(&mut [u8]) -> bool + Send + Sync>;

/// Limits apply to one cell. The engine reserves at least 1 MiB of heap.
#[derive(Debug, Clone, Copy)]
#[repr(C)]
pub struct Limits {
    /// Heap capacity in bytes. Defaults to 64 MiB.
    pub memory_bytes: u64,
    /// Zero inherits the ceiling. Each check adds 10,000 fuel to the initial 10,000.
    pub max_checks: u64,
    /// Fuel per slice. Zero disables pauses.
    pub slice: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            memory_bytes: 64 << 20,
            max_checks: 1_000_000,
            slice: 0,
        }
    }
}

impl Limits {
    fn restricted(self, cap: Self) -> Option<Self> {
        // The backend rounds smaller heaps up. Never silently exceed a requested ceiling.
        if self.memory_bytes < 1 << 20 || cap.memory_bytes < 1 << 20 {
            return None;
        }
        let default = Self::default();
        Some(Self {
            memory_bytes: if self.memory_bytes == default.memory_bytes {
                cap.memory_bytes
            } else {
                self.memory_bytes.min(cap.memory_bytes)
            },
            max_checks: if self.max_checks == default.max_checks {
                cap.max_checks
            } else {
                budget(self.max_checks, cap.max_checks)
            },
            slice: budget(self.slice, cap.slice),
        })
    }
}

fn budget(value: u64, limit: u64) -> u64 {
    match (value, limit) {
        (0, _) => limit,
        (_, 0) => value,
        _ => value.min(limit),
    }
}

/// Source syntax for a new cell.
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub(crate) enum Language {
    /// Parse a JavaScript module.
    #[default]
    Js,
    /// Erase types without type checking.
    Ts,
}

/// The largest serialized context one cell accepts, in bytes.
const MAX_CONTEXT: usize = 1 << 20;
/// The most byte handles one cell accepts, and their names and data together, in bytes.
const MAX_HANDLES: usize = 256;
const MAX_BYTES: usize = 8 << 20;

/// Single-use binary inputs by name.
pub type Bytes = BTreeMap<String, Vec<u8>>;

/// One cell's validated context and base64 byte handles, ready for its init JSON.
/// Fresh runs, manual cells and sessions share these bounds.
#[derive(Default)]
pub(crate) struct Inputs {
    pub(crate) context: Option<Box<serde_json::value::RawValue>>,
    pub(crate) bytes: BTreeMap<String, String>,
}

impl Inputs {
    pub(crate) fn new(context: Option<&Value>, bytes: &Bytes) -> Result<Self, Error> {
        let context = context.map(serde_json::value::to_raw_value).transpose()?;
        if context
            .as_ref()
            .is_some_and(|raw| raw.get().len() > MAX_CONTEXT)
        {
            return Err(Error::Limit);
        }
        let total: usize = bytes
            .iter()
            .map(|(name, data)| name.len() + data.len())
            .sum();
        if bytes.len() > MAX_HANDLES || total > MAX_BYTES {
            return Err(Error::Limit);
        }
        let bytes = bytes
            .iter()
            .map(|(name, data)| (name.clone(), base64(data)))
            .collect();
        Ok(Self { context, bytes })
    }
}

// Standard base64 with padding, which the guest's `Uint8Array.fromBase64` decodes.
fn base64(data: &[u8]) -> String {
    const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut text = String::with_capacity(data.len().div_ceil(3) * 4);
    for chunk in data.chunks(3) {
        let a = chunk.first().copied().unwrap_or_default();
        let b = chunk.get(1).copied().unwrap_or_default();
        let c = chunk.get(2).copied().unwrap_or_default();
        let word = u32::from(a) << 16 | u32::from(b) << 8 | u32::from(c);
        for (i, shift) in [18_u32, 12, 6, 0].into_iter().enumerate() {
            let index = (word >> shift & 63) as usize;
            let symbol = ALPHABET.get(index).copied().unwrap_or(b'=');
            text.push(if i <= chunk.len() {
                char::from(symbol)
            } else {
                '='
            });
        }
    }
    text
}

// Decodes the padded standard base64 that a guest's `toBase64` writes, or rejects it.
pub(crate) fn unbase64(text: &str) -> Option<Vec<u8>> {
    let chunks = text.as_bytes().chunks_exact(4);
    if !chunks.remainder().is_empty() {
        return None;
    }
    let last = chunks.len().checked_sub(1);
    let mut data = Vec::with_capacity(text.len() / 4 * 3);
    for (index, chunk) in chunks.enumerate() {
        let mut word = 0_u32;
        let mut pad = 0_u8;
        for &symbol in chunk {
            let digit = match symbol {
                b'=' if Some(index) == last => {
                    pad += 1;
                    0
                }
                _ if pad > 0 => return None,
                b'A'..=b'Z' => symbol - b'A',
                b'a'..=b'z' => symbol - b'a' + 26,
                b'0'..=b'9' => symbol - b'0' + 52,
                b'+' => 62,
                b'/' => 63,
                _ => return None,
            };
            word = word << 6 | u32::from(digit);
        }
        if pad > 2 {
            return None;
        }
        let [_, a, b, c] = word.to_be_bytes();
        data.extend([a, b, c].into_iter().take(usize::from(3 - pad)));
    }
    Some(data)
}

/// Persistent JSON values by key.
pub type Stored = BTreeMap<String, Value>;

/// Inputs for one module with optional top-level await.
#[derive(Debug, Clone)]
pub struct SpawnOptions<'a> {
    /// Erase TypeScript types before the run. `None` follows [`sandbox::JavaScriptOptions`].
    pub typescript: Option<bool>,
    /// Heap and execution budgets. Fields at their defaults inherit tool limits.
    pub limits: Limits,
    /// Initial values for `load`.
    pub stored: Stored,
    /// JSON metadata exposed as `ALL_TOOLS` without changing the compiled source.
    pub all_tools: Option<&'a serde_json::value::RawValue>,
    /// Single-use binary inputs. The guest calls `take(name)` on `bytes` from `zembed:cell`
    /// once per handle. At most 256 handles and 8 MiB of names and data. A snapshot keeps
    /// only the handles the guest has not taken.
    pub bytes: Bytes,
    /// Immutable JSON for this cell alone, read as `context` from `zembed:cell`.
    /// At most 1 MiB once serialized. Snapshots keep it.
    pub context: Option<Value>,
    /// Room for new writes, in the prelude's units of key and JSON string length.
    pub storage_bytes: u32,
    /// Seed the clock and `Math.random` so a replay with the same answers repeats the run.
    /// `None` reads the sandbox's clock and random sources.
    pub deterministic: Option<Deterministic>,
    /// Who fires timers when [`Cell::next`] drives the cell.
    pub timers: Timers,
    /// Settle these answers from [`Cell::take_answers`] in order before spawn returns, with the
    /// same source, options and `deterministic`. A run that makes another call or ends first
    /// returns [`Error::Diverged`]. A sync answer returns its reply to the guest's synchronous
    /// tool call, and a changed or missing one returns [`Error::Diverged`]. No tool or timer
    /// runs during the replay.
    pub answers: Vec<Answer>,
}

/// One settled call of a deterministic cell. Its JSON form matches the TypeScript `Answer`,
/// so answers move between the TypeScript and Rust SDKs. A synchronous tool call sets `sync`:
/// its call has id 0 and the name `tool.action`, and a failure records the message
/// `Tool failed`. Synchronous file reads and crypto bytes are not answers.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
pub struct Answer {
    /// The call as the cell made it.
    pub call: Call,
    /// The value the call resolved with, null for a timer. `None` for a rejection.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<Value>,
    /// The error message the call rejected with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
    /// The clock the host passed with the answer, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub now: Option<f64>,
    /// A replay returns this reply to the guest's synchronous call without running the tool.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub sync: bool,
}

/// A deterministic cell's answers and its replay cursor. Settles and synchronous tool calls
/// share them, so the cell and its adapter hold one tape.
#[derive(Default)]
pub(crate) struct Tape {
    answers: Vec<Answer>,
    /// The answers `spawn` replays, until it returns.
    replay: Vec<Answer>,
    /// The next answer to replay. Settles and synchronous calls advance it in the run's order.
    cursor: usize,
    /// A synchronous call differed from the answer at the cursor. The replay fails after the step.
    diverged: bool,
}

impl Tape {
    /// The recorded reply to a synchronous call during a replay, or `None` past the tape's end.
    #[cfg(feature = "web")]
    pub(crate) fn replayed(&mut self, call: &Call) -> Option<Value> {
        let recorded = self.replay.get(self.cursor)?;
        if !recorded.sync || recorded.call != *call {
            self.diverged = true;
            return Some(json!({ "failed": true }));
        }
        let recorded = recorded.clone();
        self.cursor += 1;
        let reply = match &recorded.message {
            Some(_) => json!({ "failed": true }),
            None => json!({ "value": recorded.value.clone().unwrap_or(Value::Null) }),
        };
        self.answers.push(recorded);
        Some(reply)
    }

    /// Record a synchronous call the tool answered.
    #[cfg(feature = "web")]
    pub(crate) fn keep(&mut self, call: Call, value: Option<Value>) {
        let message = value.is_none().then(|| "Tool failed".to_owned());
        self.answers.push(Answer {
            call,
            value,
            message,
            now: None,
            sync: true,
        });
    }
}

// Record a deterministic cell's answers. The adapter shares the tape for synchronous calls.
fn record(handle: &mut native::Handle, replay: Vec<Answer>) -> Arc<Mutex<Tape>> {
    let tape = Arc::new(Mutex::new(Tape {
        replay,
        ..Tape::default()
    }));
    #[cfg(feature = "web")]
    handle.set_host(Arc::new(providers::Adapter {
        tape: Some(Arc::clone(&tape)),
        ..(*handle.host()).clone()
    }));
    #[cfg(not(feature = "web"))]
    let _ = handle;
    tape
}

/// Who fires a cell's timers inside [`Cell::next`].
#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
pub enum Timers {
    /// `next` waits for each timer and fires it. A cell that waits with nothing pending fails.
    #[default]
    Auto,
    /// Each timer stays in `pending` for a host that owns time, and a cell that waits with
    /// nothing pending keeps waiting.
    Manual,
}

/// A repeatable cell. `Date` reads `started_at` until a settled call passes a later `now`,
/// `performance.now()` counts from `started_at`, and `Math.random` and crypto bytes draw from
/// `seed`. A snapshot keeps the clock and the generator.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Deterministic {
    /// A nonzero seed.
    pub seed: u64,
    /// Milliseconds since the Unix epoch.
    pub started_at: f64,
}

impl Default for SpawnOptions<'_> {
    fn default() -> Self {
        Self {
            typescript: None,
            limits: Limits::default(),
            stored: Stored::new(),
            all_tools: None,
            bytes: Bytes::new(),
            context: None,
            storage_bytes: 1 << 20,
            deterministic: None,
            timers: Timers::Auto,
            answers: Vec::new(),
        }
    }
}

impl<'a> SpawnOptions<'a> {
    /// Add a single-use binary input that the cell takes once from `zembed:cell`.
    #[must_use]
    pub fn bytes(mut self, name: impl Into<String>, data: impl Into<Vec<u8>>) -> Self {
        self.bytes.insert(name.into(), data.into());
        self
    }

    /// Attach immutable JSON that the cell reads from `zembed:cell`.
    #[must_use]
    pub fn context(mut self, context: Value) -> Self {
        self.context = Some(context);
        self
    }

    /// Erase TypeScript types, or parse plain JavaScript with `false`.
    #[must_use]
    pub const fn typescript(mut self, typescript: bool) -> Self {
        self.typescript = Some(typescript);
        self
    }

    /// Seed the clock and `Math.random`, so a replay with the same answers repeats the run.
    #[must_use]
    pub const fn deterministic(mut self, seed: u64, started_at: f64) -> Self {
        self.deterministic = Some(Deterministic { seed, started_at });
        self
    }

    /// Set the fuel per slice.
    #[must_use]
    pub const fn slice(mut self, fuel: u64) -> Self {
        self.limits.slice = fuel;
        self
    }

    /// Replay answers from [`Cell::take_answers`] before spawn returns.
    #[must_use]
    pub fn answers(mut self, answers: Vec<Answer>) -> Self {
        self.answers = answers;
        self
    }

    /// Choose who fires timers inside [`Cell::next`].
    #[must_use]
    pub const fn timers(mut self, timers: Timers) -> Self {
        self.timers = timers;
        self
    }

    /// Set the maximum number of fuel checks.
    #[must_use]
    pub const fn max_checks(mut self, checks: u64) -> Self {
        self.limits.max_checks = checks;
        self
    }

    /// Expose JSON metadata as `ALL_TOOLS`.
    #[must_use]
    pub const fn all_tools(mut self, tools: &'a serde_json::value::RawValue) -> Self {
        self.all_tools = Some(tools);
        self
    }
}

/// The current stop of a cell.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Status {
    /// Settle one pending call.
    Waiting,
    /// Continue with another fuel slice.
    Paused,
    /// The module finished successfully.
    Ok,
    /// The module threw or failed to parse. Read `State::error`.
    Failed,
    /// The engine stopped the module at a fuel or heap ceiling.
    Limited(sandbox::Limit),
}

/// A request from a cell to its host. Its JSON form matches the TypeScript `Call`.
#[derive(Debug, Clone, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(tag = "type", rename_all = "lowercase")]
pub enum Call {
    /// A promise from the `tools` proxy.
    Tool {
        /// Cell-local identifier.
        id: u32,
        /// Property name on `tools`.
        #[serde(rename = "name")]
        tool: String,
        /// JSON input or null for no argument.
        input: Value,
        /// True for no argument or an explicit `undefined`, never for `null`.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        omitted: bool,
    },
    /// A callback from `setTimeout`.
    Timer {
        /// Call identifier, distinct from the JavaScript timer handle.
        id: u32,
        /// Delay in whole milliseconds.
        #[serde(rename = "delayMs")]
        delay_ms: u32,
    },
}

impl Call {
    /// Return the id for settlement.
    pub fn id(&self) -> u32 {
        match self {
            Self::Tool { id, .. } | Self::Timer { id, .. } => *id,
        }
    }
}

/// Content for the model, from `text`, `image`, `audio`, `generatedImage` and `content`.
#[derive(Debug, Clone, PartialEq)]
pub enum Output {
    /// Text after guest serialization.
    Text(String),
    /// An inline image.
    Image {
        /// Data URL including the scheme.
        data_url: String,
        /// Requested detail level.
        detail: String,
    },
    /// An inline audio clip.
    Audio {
        /// Data URL including the scheme.
        data_url: String,
    },
}

/// The `console` method of a log line.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LogLevel {
    /// `console.debug`.
    Debug,
    /// `console.error`.
    Error,
    /// `console.info`.
    Info,
    /// `console.log`.
    Log,
    /// `console.warn`.
    Warn,
}

impl LogLevel {
    /// Return the method name, as the report and a nested run's reply spell it.
    pub const fn name(self) -> &'static str {
        match self {
            Self::Debug => "debug",
            Self::Error => "error",
            Self::Info => "info",
            Self::Log => "log",
            Self::Warn => "warn",
        }
    }
}

/// One `console` call: its method and its arguments joined with spaces.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Log {
    /// The `console` method.
    pub level: LogLevel,
    /// Arguments joined with spaces: strings as written, errors by stack, others as `text`
    /// prints them.
    pub text: String,
}

/// One effect in a cell report.
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    /// New host request.
    Call(Call),
    /// Text, image or audio from the module.
    Output(Output),
    /// Write to persistent storage.
    Store {
        /// Storage key.
        key: String,
        /// New JSON value.
        value: Value,
    },
    /// Timer call id to discard.
    Cleared(u32),
    /// One-way message from `cell.emit`. It shares the run's output budget but never
    /// enters `Run::output`.
    Message {
        /// Message name.
        name: String,
        /// JSON value, or null when the guest passed none.
        data: Value,
    },
    /// A `console` line. It shares the run's output budget and enters `Run::logs`.
    Log(Log),
    /// Text from `notify`. It shares the run's output budget but never enters `Run::output`.
    Notice(String),
    /// Explicit `yield_control` request.
    Yield,
}

/// A guest exception or a diagnostic from the engine.
#[derive(Debug, Clone, PartialEq)]
pub struct Failure {
    /// Diagnostic without stack frames.
    pub message: String,
    /// Full diagnostic when the engine reports a stack.
    pub stack: Option<String>,
}

impl From<String> for Failure {
    fn from(message: String) -> Self {
        match message.split_once("\n    at ") {
            Some((summary, _)) => Self {
                message: summary.into(),
                stack: Some(message),
            },
            None => Self {
                message,
                stack: None,
            },
        }
    }
}

/// Host-visible state after a step.
#[derive(Debug, Clone, PartialEq)]
pub struct State {
    /// Reason the cell stopped.
    pub status: Status,
    /// Only the last step's events. A pause emits none.
    pub events: Vec<Event>,
    /// Calls still open across all steps, excluding cleared timers.
    pub pending: Vec<Call>,
    /// Failure diagnostic for a failed module.
    pub error: Option<Failure>,
    /// Set when the status is `Ok` and the run produced a value: the top-level `return`
    /// value, or else the last expression statement's.
    pub value: Option<Value>,
}

/// Host errors. A script exception instead sets `State::error` and `Status::Failed`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// The machine no longer accepts operations.
    Closed,
    /// The machine lacks the requested tool.
    Denied,
    /// The machine cannot admit a cell within the requested budget.
    Limit,
    /// Native cell allocation failed.
    Open,
    /// Snapshot data failed validation or exceeds available memory.
    Restore,
    /// A replayed answer finds another call, or the run ended before the answers did.
    Diverged,
    /// Another build or image wrote the snapshot. Restore it with the release that wrote it.
    StaleSnapshot,
    /// The cell cannot write a snapshot.
    Snapshot,
    /// Finish a restored turn or restore a checkpoint after failure or abandonment.
    SessionUnavailable,
    /// No call awaits this answer.
    UnknownCall,
    /// Only a paused cell accepts `proceed`.
    NotPaused,
    /// Native data does not match the report format.
    InvalidReport,
    /// One native report exceeds 16 MiB.
    ReportLimit,
    /// The host interrupted an automatic run.
    Canceled,
    /// The host cannot schedule a timer.
    Timer,
    /// The requested delay exceeds the 32-bit millisecond limit.
    TimerLimit,
    /// [`Cell::next`] found no call settled since its last return.
    Unanswered,
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Closed => "machine closed",
            Self::Denied => "tool denied",
            Self::Limit => "machine limit too low for a cell",
            Self::Open => "cannot allocate cell",
            Self::Restore => "cannot restore snapshot",
            Self::Diverged => "replay diverged from its answers",
            Self::StaleSnapshot => "snapshot from another build",
            Self::Snapshot => "cannot snapshot cell",
            Self::SessionUnavailable => "session unavailable",
            Self::UnknownCall => "cell does not wait on this call",
            Self::NotPaused => "cell is not paused",
            Self::InvalidReport => "invalid cell report",
            Self::ReportLimit => "report exceeds 16 MiB",
            Self::Canceled => "run canceled",
            Self::Timer => "cannot start timer",
            Self::TimerLimit => "invalid timer delay",
            Self::Unanswered => "no call answered since the last pass",
        })
    }
}

impl std::error::Error for Error {}

impl sandbox::JavaScript {
    /// Run a module to the first pause, wait or end. The cell owns a copy of its source.
    ///
    /// # Errors
    /// Returns an error on allocation or report decoding failure.
    pub fn spawn(&self, source: &str) -> Result<Cell, Error> {
        self.spawn_with(source, SpawnOptions::default())
    }

    /// Run a module with explicit settings and manual settlement.
    ///
    /// # Errors
    /// Returns an error on allocation or report decoding failure.
    pub fn spawn_with(&self, source: &str, options: SpawnOptions<'_>) -> Result<Cell, Error> {
        self.spawn_reusing(source, options, None)
    }

    /// Discard a previous cell and reuse its allocation when the limits match.
    ///
    /// # Errors
    /// Returns an error on allocation or report decoding failure.
    pub fn spawn_reusing(
        &self,
        source: &str,
        options: SpawnOptions<'_>,
        previous: Option<Cell>,
    ) -> Result<Cell, Error> {
        let options_for_cell = SessionOptions {
            limits: options.limits,
            stored: options.stored,
            all_tools: options.all_tools,
            bytes: options.bytes,
            context: options.context,
            storage_bytes: options.storage_bytes,
        };
        if !options.answers.is_empty() && options.deterministic.is_none() {
            return Err(Error::Limit);
        }
        let (mut handle, context) = self.allocate(options_for_cell, previous, false)?;
        let replaying = !options.answers.is_empty();
        let mut tape = None;
        if let Some(seeded) = options.deterministic {
            handle.deterministic(seeded.seed, seeded.started_at)?;
            // The tape replays before the first step, which can make synchronous calls.
            tape = Some(record(&mut handle, options.answers));
        }
        let status = handle.spawn(source, self.shared.language(options.typescript), &context)?;
        let mut cell = Cell::new(handle, Some(Arc::clone(&self.shared)));
        cell.supplied = self.supplied(options.timers);
        cell.tape = tape;
        if options.timers == Timers::Manual {
            cell.waits = Waits::Host;
        }
        cell.update(status)?;
        if replaying {
            cell.replay()?;
        }
        Ok(cell)
    }

    fn allocate(
        &self,
        options: SessionOptions<'_>,
        previous: Option<Cell>,
        session: bool,
    ) -> Result<(native::Handle, String), Error> {
        #[derive(serde::Serialize)]
        struct Entry {
            key: String,
            value: String,
        }
        #[derive(serde::Serialize)]
        struct Init<'a> {
            stored: Vec<Entry>,
            room: u32,
            ordered: bool,
            #[serde(skip_serializing_if = "Option::is_none")]
            grants: Option<Vec<&'a str>>,
            #[serde(skip_serializing_if = "Option::is_none")]
            sync: Option<Vec<&'a str>>,
            #[serde(skip_serializing_if = "Option::is_none")]
            all_tools: Option<&'a serde_json::value::RawValue>,
            #[serde(skip_serializing_if = "Option::is_none")]
            context: Option<&'a serde_json::value::RawValue>,
            #[serde(skip_serializing_if = "BTreeMap::is_empty")]
            bytes: &'a BTreeMap<String, String>,
        }
        self.check()?;
        let inputs = Inputs::new(options.context.as_ref(), &options.bytes)?;
        let context = serde_json::to_string(&Init {
            stored: options
                .stored
                .into_iter()
                .map(|(key, value)| Entry {
                    key,
                    value: value.to_string(),
                })
                .collect(),
            room: match self.storage_bytes {
                Some(cap) if options.storage_bytes == 1 << 20 => cap,
                Some(cap) => cap.min(options.storage_bytes),
                None => options.storage_bytes,
            },
            ordered: true,
            grants: session.then(|| self.names()),
            // Manual cells take the granted synchronous tools too, as in the other SDKs.
            sync: Some(self.sync_names()),
            all_tools: options.all_tools,
            context: inputs.context.as_deref(),
            bytes: &inputs.bytes,
        })?;
        let handle = native::Handle::open(
            previous.map(|cell| cell.handle),
            options.limits.restricted(self.limits).ok_or(Error::Open)?,
            self.shared.image.clone(),
            #[cfg(feature = "web")]
            self.providers(),
        )?;
        let mut handle = handle;
        handle.journal(self.shared.journal.as_ref());
        Ok((handle, context))
    }

    /// Restore under the machine's limits and grants. No outstanding call runs again.
    /// Raw snapshots omit host restrictions. Restore with the same or narrower grants.
    /// The first wait reports the values the cell stored before the snapshot as store events,
    /// and the cell keeps waiting when nothing is pending, as under [`Timers::Manual`].
    ///
    /// # Errors
    /// Returns an error for invalid snapshots or insufficient heap space.
    pub fn restore(&self, snapshot: &[u8]) -> Result<Cell, Error> {
        self.restore_with_limits(
            snapshot,
            Limits {
                max_checks: 0,
                ..Limits::default()
            },
        )
    }

    /// Select a larger heap for snapshots whose live data exceeds the default heap.
    /// The snapshot carries no authority. This tool's grants apply to the restored cell.
    ///
    /// # Errors
    /// Returns an error for invalid snapshots or insufficient heap space.
    pub fn restore_with_limits(&self, snapshot: &[u8], limits: Limits) -> Result<Cell, Error> {
        self.thaw(snapshot, limits, false)
    }

    fn thaw(&self, snapshot: &[u8], limits: Limits, session: bool) -> Result<Cell, Error> {
        self.check()?;
        let (handle, status) = native::Handle::restore(
            snapshot,
            limits.restricted(self.limits).ok_or(Error::Restore)?,
            self.shared.image.clone(),
            session,
            #[cfg(feature = "web")]
            self.providers(),
        )?;
        let mut handle = handle;
        handle.journal(self.shared.journal.as_ref());
        // A thawed deterministic cell keeps recording. Bit 0x40 beside the phase marks it.
        let tape = snapshot
            .get(8)
            .is_some_and(|byte| byte & 0x40 != 0)
            .then(|| record(&mut handle, Vec::new()));
        let mut cell = Cell::new(handle, Some(Arc::clone(&self.shared)));
        cell.supplied = self.supplied(Timers::Auto);
        cell.tape = tape;
        // A session turn reports only its own writes, so only a cell recovers its stores.
        if !session {
            cell.waits = Waits::Restored;
        }
        if status != Status::Ok {
            cell.recover_pending = status == Status::Paused;
            cell.update(status)?;
            // The pending list carries the calls. Only the stored values remain events.
            let restored = cell.waits == Waits::Restored;
            cell.state
                .events
                .retain(|event| restored && matches!(event, Event::Store { .. }));
        }
        Ok(cell)
    }
}

// An answer records the call it settled, so a replay can check the run made the same call.
fn answer(
    pending: &[Call],
    index: usize,
    value: &str,
    failed: bool,
    now: Option<f64>,
) -> Result<Answer, Error> {
    let call = pending.get(index).ok_or(Error::UnknownCall)?.clone();
    // Every settle path passes JSON its caller already validated or encoded.
    let value: Value = serde_json::from_str(value).map_err(|_| Error::InvalidReport)?;
    let (value, message) = if failed {
        let message = match value {
            Value::String(text) => text,
            other => other.to_string(),
        };
        (None, Some(message))
    } else {
        (Some(value), None)
    };
    Ok(Answer {
        call,
        value,
        message,
        now,
        sync: false,
    })
}

/// Who decides how long a cell with nothing pending waits.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Waits {
    /// The cell fails, since automatic timers leave nothing to settle it.
    Fail,
    /// A host that owns time keeps it waiting.
    Host,
    /// A restored cell keeps waiting, and its first wait reports its earlier stores.
    Restored,
}

/// An independent cell. Dropping the cell releases all native memory, even at a pause.
pub struct Cell {
    handle: native::Handle,
    owner: Option<Arc<sandbox::Shared>>,
    state: State,
    recover_pending: bool,
    /// Whether a cell with nothing pending keeps waiting, and whether it recovers its stores.
    waits: Waits,
    /// The [`Cell::next`] loop, absent while a pass runs and after a pass fails.
    supplied: Option<Box<run::Loop>>,
    /// Set while a pass runs. A pass dropped or failed midway leaves it set and closes the cell.
    passing: bool,
    /// Counts reports and settlements, so the loop reads each report once and needs an answer.
    steps: u64,
    settled: u64,
    /// Only a deterministic cell records, since only its run repeats from the same answers.
    tape: Option<Arc<Mutex<Tape>>>,
}

impl Cell {
    fn new(handle: native::Handle, owner: Option<Arc<sandbox::Shared>>) -> Self {
        Self {
            handle,
            owner,
            state: State {
                status: Status::Ok,
                events: vec![],
                pending: vec![],
                error: None,
                value: None,
            },
            recover_pending: false,
            waits: Waits::Fail,
            supplied: None,
            passing: false,
            steps: 0,
            settled: 0,
            tape: None,
        }
    }

    /// Move out the answers settled since the last take, oldest first, including the loop's and
    /// those a replay settled. Empty unless the cell is deterministic.
    pub fn take_answers(&mut self) -> Vec<Answer> {
        self.tape
            .as_ref()
            .and_then(|tape| {
                tape.lock()
                    .ok()
                    .map(|mut tape| std::mem::take(&mut tape.answers))
            })
            .unwrap_or_default()
    }

    // Each answer must settle the call the run makes at that point, or the run diverged. The
    // guest's synchronous calls take sync answers from the tape during the steps.
    fn replay(&mut self) -> Result<(), Error> {
        let tape = Arc::clone(self.tape.as_ref().ok_or(Error::Diverged)?);
        let lock = || tape.lock().map_err(|_poison| Error::Diverged);
        loop {
            // The guard ends before each step, which can make synchronous calls.
            let answer = {
                let held = lock()?;
                if held.diverged {
                    return Err(Error::Diverged);
                }
                let Some(answer) = held.replay.get(held.cursor).cloned() else {
                    break;
                };
                answer
            };
            if self.state.status == Status::Paused {
                self.advance()?;
                continue;
            }
            // A sync answer at the cursor while the run waits is a call it never made.
            if answer.sync || self.state.status != Status::Waiting {
                return Err(Error::Diverged);
            }
            let id = answer.call.id();
            let call = self.state.pending.iter().find(|call| call.id() == id);
            if call != Some(&answer.call) {
                return Err(Error::Diverged);
            }
            lock()?.cursor += 1;
            let (value, failed) = match (&answer.value, &answer.message) {
                (_, Some(message)) => (Value::String(message.clone()), true),
                (Some(value), None) => (value.clone(), false),
                (None, None) => (Value::Null, false),
            };
            self.settle_inner(id, &value.to_string(), failed, answer.now)?;
        }
        let mut held = lock()?;
        held.replay = Vec::new();
        held.cursor = 0;
        // As after a thaw, the stop reports the pending list, not the replayed effects.
        self.state.events.clear();
        Ok(())
    }

    /// Borrow the last stop until the next step.
    pub fn state(&self) -> &State {
        &self.state
    }

    /// Move the current effects to the host. Pending calls remain available for settlement.
    pub fn drain_events(&mut self) -> std::vec::Drain<'_, Event> {
        self.state.events.drain(..)
    }

    /// Fulfill a tool promise or fire a timer.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn resolve(&mut self, id: u32, value: impl Into<Value>) -> Result<&State, Error> {
        self.settle(id, &value.into().to_string(), false)
    }

    /// Reject a tool promise with an error inside the cell.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn reject(&mut self, id: u32, reason: impl Into<Value>) -> Result<&State, Error> {
        self.settle(id, &reason.into().to_string(), true)
    }

    /// Move a deterministic cell's clock to `now`, in milliseconds since the Unix epoch, then
    /// fulfill a call. The clock never runs backwards. Other cells ignore `now`.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn resolve_at(
        &mut self,
        id: u32,
        value: impl Into<Value>,
        now: f64,
    ) -> Result<&State, Error> {
        self.settle_at(id, &value.into().to_string(), false, Some(now))
    }

    /// Move a deterministic cell's clock to `now`, then reject a tool promise.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn reject_at(
        &mut self,
        id: u32,
        reason: impl Into<Value>,
        now: f64,
    ) -> Result<&State, Error> {
        self.settle_at(id, &reason.into().to_string(), true, Some(now))
    }

    /// Move a deterministic cell's clock to `now`, then settle a call from validated JSON.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn settle_json_at(
        &mut self,
        id: u32,
        value: &serde_json::value::RawValue,
        failed: bool,
        now: f64,
    ) -> Result<&State, Error> {
        self.settle_at(id, value.get(), failed, Some(now))
    }

    /// Settle a call from validated JSON without decoding and encoding it again.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn settle_json(
        &mut self,
        id: u32,
        value: &serde_json::value::RawValue,
        failed: bool,
    ) -> Result<&State, Error> {
        self.settle(id, value.get(), failed)
    }

    fn settle(&mut self, id: u32, value: &str, failed: bool) -> Result<&State, Error> {
        self.settle_at(id, value, failed, None)
    }

    fn settle_at(
        &mut self,
        id: u32,
        value: &str,
        failed: bool,
        now: Option<f64>,
    ) -> Result<&State, Error> {
        self.usable()?;
        self.settle_inner(id, value, failed, now)
    }

    // The `next` loop settles here while its pass holds the cell.
    fn settle_inner(
        &mut self,
        id: u32,
        value: &str,
        failed: bool,
        now: Option<f64>,
    ) -> Result<&State, Error> {
        if let Some(owner) = &self.owner {
            owner.check()?;
        }
        if self.state.status != Status::Waiting {
            return Err(Error::UnknownCall);
        }
        let index = self
            .state
            .pending
            .iter()
            .position(|call| call.id() == id)
            .ok_or(Error::UnknownCall)?;
        // The answer enters the tape before the step, whose synchronous calls follow it.
        let kept = match &self.tape {
            Some(tape) => {
                let kept = answer(&self.state.pending, index, value, failed, now)?;
                let mut held = tape.lock().map_err(|_poison| Error::InvalidReport)?;
                held.answers.push(kept);
                Some(held.answers.len() - 1)
            }
            None => None,
        };
        if let Some(time) = now {
            self.handle.advance(time);
        }
        let status = self.handle.settle(id, value, failed);
        if let (Err(_), Some(at), Some(tape)) = (&status, kept, &self.tape) {
            // A failed settle records nothing.
            if let Ok(mut held) = tape.lock() {
                held.answers.remove(at);
            }
        }
        let status = status?;
        self.state.pending.remove(index);
        self.settled += 1;
        self.update(status)
    }

    /// Resume execution for one slice.
    ///
    /// # Errors
    /// Returns an error outside a pause or on an invalid report.
    pub fn proceed(&mut self) -> Result<&State, Error> {
        self.usable()?;
        self.advance()
    }

    // The `next` loop proceeds here while its pass holds the cell.
    fn advance(&mut self) -> Result<&State, Error> {
        if self.state.status != Status::Paused {
            return Err(Error::NotPaused);
        }
        let status = self.handle.proceed()?;
        self.update(status)
    }

    /// Return the raw portable snapshot of a waiting or paused cell.
    ///
    /// # Errors
    /// Returns an error after termination or when the snapshot exceeds 8 MiB.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, Error> {
        self.usable()?;
        if !matches!(self.state.status, Status::Waiting | Status::Paused) {
            return Err(Error::Snapshot);
        }
        self.handle.snapshot()
    }

    /// Run the sandbox's tools and timers until every pending call is the host's, then borrow
    /// the state, or return `None` once the cell ends. No supplied call runs between returns, so
    /// a snapshot after `next` holds none. Settle at least one call before the next `next`, or
    /// it returns [`Error::Unanswered`]. The events gather every report since the last return.
    /// A pass that fails or that the caller drops midway closes the cell.
    ///
    /// # Errors
    /// Returns an error on close, an unanswered pass or an invalid report.
    pub async fn next(&mut self) -> Result<Option<&State>, Error> {
        self.usable()?;
        let mut supplied = self.supplied.take().ok_or(Error::Denied)?;
        self.passing = true;
        let more = supplied.pass(self).await?;
        self.passing = false;
        self.supplied = Some(supplied);
        Ok(more.then_some(&self.state))
    }

    /// Take the outcome once [`Cell::next`] returns `None`, as an automatic run returns it.
    pub fn result(&mut self) -> Option<Result<Run, RunError>> {
        self.supplied.as_mut()?.result.take()
    }

    fn usable(&self) -> Result<(), Error> {
        if let Some(owner) = &self.owner {
            owner.check()?;
        }
        if self.passing {
            return Err(Error::Closed);
        }
        Ok(())
    }

    fn update(&mut self, status: Status) -> Result<&State, Error> {
        self.steps += 1;
        self.state.events.clear();
        self.state.error = None;
        self.state.value = None;
        self.state.status = status;
        if status == Status::Paused {
            return Ok(&self.state);
        }
        // Never permit a second settlement after a report failed to decode.
        self.state.status = Status::Failed;
        let mut events = std::mem::take(&mut self.state.events);
        let (error, value) = report::decode(self.handle.report(false)?, &mut events)?;
        if status != Status::Waiting {
            self.state.pending.clear();
        } else if self.recover_pending {
            // A pause inside a settlement can hide other calls from before the snapshot.
            let mut waiting = Vec::new();
            report::decode(self.handle.report(true)?, &mut waiting)?;
            // A key the report writes again keeps only the report's later events.
            let written: Vec<String> = events
                .iter()
                .filter_map(|event| match event {
                    Event::Store { key, .. } => Some(key.clone()),
                    _ => None,
                })
                .collect();
            let mut stores = Vec::new();
            self.state.pending.clear();
            for event in waiting {
                match event {
                    Event::Call(call) => self.state.pending.push(call),
                    Event::Store { ref key, .. }
                        if self.waits == Waits::Restored && !written.contains(key) =>
                    {
                        stores.push(event);
                    }
                    _ => (),
                }
            }
            stores.append(&mut events);
            events = stores;
            self.recover_pending = false;
        } else {
            for event in &events {
                match event {
                    Event::Call(call) => self.state.pending.push(call.clone()),
                    Event::Cleared(id) => self.state.pending.retain(|call| call.id() != *id),
                    _ => (),
                }
            }
        }
        // A host that owns time, or a restored cell's host, decides how long an idle cell waits.
        let stalled =
            status == Status::Waiting && self.state.pending.is_empty() && self.waits == Waits::Fail;
        self.state.status = if stalled {
            Status::Failed
        } else if status == Status::Failed {
            self.handle.limit()?.map_or(Status::Failed, Status::Limited)
        } else {
            status
        };
        self.state.events = events;
        if self.state.status == Status::Ok {
            self.state.value = value;
        }
        self.state.error = if stalled {
            Some(Failure::from(
                "The cell waits without a pending call.".to_owned(),
            ))
        } else {
            error.map(Failure::from)
        };
        Ok(&self.state)
    }
}
