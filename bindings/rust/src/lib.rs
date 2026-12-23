//! Drive JavaScript and TypeScript cells through the JavaScript tool on [`Sandbox`].
//! On bare Wasm, install `WasmHost` before starting cells and drive timers through `spawn`.
mod abi;
pub mod backends;
pub mod image;
mod listeners;
mod native;
pub mod net;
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
    sync::{Arc, OnceLock},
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

/// Limits apply to one cell. The engine reserves at least 1 MiB of heap. A field left `None`
/// inherits the tool's ceiling, or the core's default without one.
#[derive(Debug, Default, Clone, Copy)]
pub struct Limits {
    /// Heap capacity in bytes. The core's default is 64 MiB.
    pub memory_bytes: Option<u64>,
    /// Zero inherits the ceiling. Each check adds 10,000 fuel to the initial 10,000. The
    /// core's default is 1,000,000.
    pub max_checks: Option<u64>,
    /// Fuel per slice. Zero disables pauses, as the core's default does.
    pub slice: Option<u64>,
}

/// Single-use binary inputs by name.
pub type Bytes = BTreeMap<String, Vec<u8>>;

// Standard base64 with padding, which the guest's `Uint8Array.fromBase64` decodes.
pub(crate) fn base64(data: &[u8]) -> String {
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

// Decodes standard base64 with padding, as the core writes it. Any other text returns `None`.
pub(crate) fn unbase64(text: &str) -> Option<Vec<u8>> {
    let bytes = text.as_bytes();
    if bytes.len() % 4 != 0 {
        return None;
    }
    let value = |symbol: u8| -> Option<u32> {
        match symbol {
            b'A'..=b'Z' => Some(u32::from(symbol - b'A')),
            b'a'..=b'z' => Some(u32::from(symbol - b'a') + 26),
            b'0'..=b'9' => Some(u32::from(symbol - b'0') + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    };
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    let last = bytes.len() / 4;
    for (index, chunk) in bytes.chunks(4).enumerate() {
        let pad = chunk
            .iter()
            .rev()
            .take_while(|&&symbol| symbol == b'=')
            .count();
        if pad > 2 || (pad != 0 && index + 1 != last) {
            return None;
        }
        let mut word = 0_u32;
        for &symbol in chunk.get(..4 - pad)? {
            word = word << 6 | value(symbol)?;
        }
        word <<= 6 * u32::try_from(pad).ok()?;
        let [_, a, b, c] = word.to_be_bytes();
        out.extend_from_slice([a, b, c].get(..3 - pad)?);
    }
    Some(out)
}

/// Persistent JSON values by key, in the guest's insertion order, as `Object.entries` lists them.
pub type Stored = serde_json::Map<String, Value>;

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
    /// Room for new writes, in the prelude's units of key and JSON string length. `None`
    /// inherits the tool's room, or the core's 1 MiB without one.
    pub storage_bytes: Option<u32>,
    /// Seed the clock and `Math.random` so a replay with the same answers repeats the run.
    /// `None` reads the sandbox's clock and random sources.
    pub deterministic: Option<Deterministic>,
    /// Who fires timers when [`Cell::next`] drives the cell.
    pub timers: Timers,
    /// Settle these answers from [`Cell::take_answers`] in order before spawn returns, with the
    /// same source, options and `deterministic`. A run that makes another call or ends first
    /// returns [`Error::Diverged`]. A sync answer returns its reply to the guest's synchronous
    /// tool call, and a changed or missing one returns [`Error::Diverged`]. A clock run returns
    /// its readings to the run's clock reads, and a read at another point returns
    /// [`Error::Diverged`]. No tool or timer runs during the replay. A waiting first stop
    /// reports the values the cell holds as store events, as a restore does, and no other events.
    pub answers: Vec<Answer>,
    /// Names the run. Every operation ID of its calls starts with it. A replay with `answers`
    /// takes the recorded run's ID and fails with [`Error::Diverged`] without one. An ID with
    /// `/` fails with [`Error::Unsupported`]. A checkpoint keeps it. `None` takes 16 random hex
    /// digits.
    pub id: Option<String>,
}

/// One journaled response to a pending call. The first pass delivers replies in slice order.
#[derive(Debug, Clone, PartialEq, serde::Serialize)]
#[serde(untagged)]
pub enum Reply {
    /// Fulfill a call or fire a timer.
    Resolve {
        /// Pending call ID.
        id: u32,
        /// Result, or null for a timer.
        value: Value,
        /// Deterministic clock advance in milliseconds.
        #[serde(skip_serializing_if = "Option::is_none")]
        now: Option<f64>,
    },
    /// Reject a call with an error inside the guest.
    Reject {
        /// Pending call ID.
        id: u32,
        /// Error message.
        message: String,
        /// Deterministic clock advance in milliseconds.
        #[serde(skip_serializing_if = "Option::is_none")]
        now: Option<f64>,
    },
}

/// One settled call of a deterministic cell. Its JSON form matches the TypeScript `Answer`,
/// so answers move between the TypeScript and Rust SDKs. A synchronous tool call sets `sync`:
/// its call has id 0 and the name `tool.action`, and a failure records the message
/// `Tool failed`. The clock reads between two other answers form one answer with
/// [`Call::Clock`], whose value lists `[milliseconds, count]` readings: whole milliseconds since
/// the Unix epoch and the consecutive reads that returned them. Node file calls record
/// `fs.sync` answers. Crypto bytes draw from the seed.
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

/// A repeatable cell. `Date` and `performance.now()` read the sandbox's clock in whole
/// milliseconds, never earlier than `started_at`, a settled call's `now` or an earlier read, and
/// the cell records each reading in its answers. `performance.now()` counts from `started_at`,
/// and `Math.random` and crypto bytes draw from `seed`. A snapshot keeps the clock and the
/// generator.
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
            storage_bytes: None,
            deterministic: None,
            timers: Timers::Auto,
            answers: Vec::new(),
            id: None,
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
        self.limits.slice = Some(fuel);
        self
    }

    /// Replay answers from [`Cell::take_answers`] before spawn returns.
    #[must_use]
    pub fn answers(mut self, answers: Vec<Answer>) -> Self {
        self.answers = answers;
        self
    }

    /// Name the run, which starts every operation ID of its calls.
    #[must_use]
    pub fn id(mut self, id: impl Into<String>) -> Self {
        self.id = Some(id.into());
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
        self.limits.max_checks = Some(checks);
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
        /// The stable operation ID: the run's ID, the call number of each enclosing call from
        /// the root, then this call's number, joined by `/`. A replay, a restored checkpoint and
        /// a takeover issue the same ID. Empty in recorded answers.
        #[serde(
            rename = "operationId",
            default,
            skip_serializing_if = "String::is_empty"
        )]
        operation_id: String,
    },
    /// A callback from `setTimeout`.
    Timer {
        /// Call identifier, distinct from the JavaScript timer handle.
        id: u32,
        /// Delay in whole milliseconds.
        #[serde(rename = "delayMs")]
        delay_ms: u32,
    },
    /// A run of clock reads in a deterministic cell's [`Answer`], never a pending call or event.
    Clock,
}

impl Call {
    /// Return the id for settlement.
    pub fn id(&self) -> u32 {
        match self {
            Self::Tool { id, .. } | Self::Timer { id, .. } => *id,
            Self::Clock => 0,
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

/// Outstanding calls in issue order. The core retires stable slots, so reading only a stop's
/// status or events never copies the surviving calls. A slice read materializes them once.
#[derive(Clone, Default)]
pub struct Pending {
    slots: Vec<Option<Call>>,
    ordered: OnceLock<Vec<Call>>,
    count: usize,
}

impl Pending {
    /// Number of outstanding calls without copying them.
    pub const fn len(&self) -> usize {
        self.count
    }

    /// Whether every call has settled.
    pub const fn is_empty(&self) -> bool {
        self.count == 0
    }

    /// Borrow the calls in issue order until the next step.
    pub fn as_slice(&self) -> &[Call] {
        self.ordered
            .get_or_init(|| self.slots.iter().flatten().cloned().collect())
    }
}

impl From<Vec<Call>> for Pending {
    fn from(calls: Vec<Call>) -> Self {
        Self {
            count: calls.len(),
            slots: calls.into_iter().map(Some).collect(),
            ordered: OnceLock::new(),
        }
    }
}

impl std::ops::Deref for Pending {
    type Target = [Call];

    fn deref(&self) -> &[Call] {
        self.as_slice()
    }
}

impl AsRef<[Call]> for Pending {
    fn as_ref(&self) -> &[Call] {
        self.as_slice()
    }
}

impl<T: AsRef<[Call]>> PartialEq<T> for Pending {
    fn eq(&self, other: &T) -> bool {
        self.as_slice() == other.as_ref()
    }
}

impl fmt::Debug for Pending {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_list().entries(self).finish()
    }
}

impl<'a> IntoIterator for &'a Pending {
    type Item = &'a Call;
    type IntoIter = std::iter::Flatten<std::slice::Iter<'a, Option<Call>>>;

    fn into_iter(self) -> Self::IntoIter {
        self.slots.iter().flatten()
    }
}

impl IntoIterator for Pending {
    type Item = Call;
    type IntoIter = std::iter::Flatten<std::vec::IntoIter<Option<Call>>>;

    fn into_iter(self) -> Self::IntoIter {
        self.slots.into_iter().flatten()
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
    pub pending: Pending,
    /// Failure diagnostic for a failed module.
    pub error: Option<Failure>,
    /// Set when the status is `Ok` and the run produced a value: the top-level `return`
    /// value, or else the last expression statement's.
    pub value: Option<Value>,
}

/// The sandbox spec version this build implements and each checkpoint records. It changes only
/// with behavior a guest or host observes.
#[expect(
    clippy::cast_possible_truncation,
    reason = "The contract keeps the spec version within u32."
)]
pub const SPEC_VERSION: u32 = abi::bounds::SPEC_VERSION as u32;

/// Why a restore refuses a checkpoint another release wrote.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Incompatibility {
    /// The checkpoint has another byte format.
    Format,
    /// The checkpoint records another sandbox spec version.
    SpecVersion,
    /// The checkpoint holds a realm another engine build wrote.
    Fingerprint,
}

/// Why a restore refused a snapshot's locales: `locale TAG differs`, `locale TAG missing` or
/// `locale TAG extra`, as the core words it. Empty when another cause made the snapshot stale.
#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub struct Refusal {
    len: u8,
    text: [u8; 32],
}

impl Refusal {
    /// The refusal from the core's text. Text past 32 bytes or not UTF-8 reads as empty.
    pub(crate) fn of(bytes: &[u8]) -> Self {
        let mut refusal = Self::default();
        let utf8 = std::str::from_utf8(bytes).is_ok();
        if let Some(text) = refusal.text.get_mut(..bytes.len()).filter(|_| utf8) {
            text.copy_from_slice(bytes);
            refusal.len = u8::try_from(bytes.len()).unwrap_or(0);
        }
        refusal
    }

    /// The refusal's text, such as `locale de-DE differs`, or empty.
    #[must_use]
    pub fn as_str(&self) -> &str {
        let text = self.text.get(..usize::from(self.len)).unwrap_or(&[]);
        std::str::from_utf8(text).unwrap_or("")
    }
}

impl fmt::Debug for Refusal {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        fmt::Debug::fmt(self.as_str(), f)
    }
}

/// Host errors. A script exception instead sets `State::error` and `Status::Failed`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Error {
    /// The machine no longer accepts operations.
    Closed,
    /// The machine lacks the requested tool.
    Denied,
    /// The machine cannot admit a cell within the requested budget, or a snapshot or restore
    /// exceeds its memory.
    Limit,
    /// The core returned no handle for a new cell or session.
    Open,
    /// Snapshot or image data failed validation.
    Restore,
    /// A replayed answer finds another call, or the run ended before the answers did.
    Diverged,
    /// The build, image, workspace, grants or locales changed. The refusal names a locale
    /// cause, such as `locale fr extra`, and is empty for any other cause.
    StaleSnapshot(Refusal),
    /// Another release wrote the checkpoint, for this reason. Nothing ran.
    Incompatible(Incompatibility),
    /// Finish a restored turn or restore a checkpoint after failure or abandonment.
    SessionUnavailable,
    /// No call awaits this answer.
    UnknownCall,
    /// Only a paused cell accepts `proceed`.
    NotPaused,
    /// The value does not match the pending call's reply format, or the options hold a key the
    /// cell cannot apply.
    InvalidJson,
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
    /// The host still runs a call of the cell, so a snapshot would miss its answer.
    Busy,
    /// A later owner claimed the workspace.
    OwnershipLost,
    /// The store failed to read or write a block.
    Storage,
    /// The store could not confirm a commit.
    Uncertain,
    /// The stored workspace failed validation.
    Corrupt,
    /// This operation cannot capture the cell or its workspace, or the core refused it for a
    /// reason this enum does not name.
    Unsupported,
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
            Self::StaleSnapshot(refusal) if !refusal.as_str().is_empty() => refusal.as_str(),
            Self::StaleSnapshot(_) => "the build, image, workspace, grants or locales changed",
            Self::Incompatible(Incompatibility::Format) => "checkpoint has another format",
            Self::Incompatible(Incompatibility::SpecVersion) => {
                "checkpoint has another spec version"
            }
            Self::Incompatible(Incompatibility::Fingerprint) => {
                "checkpoint has another engine fingerprint"
            }
            Self::SessionUnavailable => "session unavailable",
            Self::UnknownCall => "cell does not wait on this call",
            Self::NotPaused => "cell is not paused",
            Self::InvalidJson => "invalid reply for pending call",
            Self::InvalidReport => "invalid cell report",
            Self::ReportLimit => "report exceeds 16 MiB",
            Self::Canceled => "run canceled",
            Self::Timer => "cannot start timer",
            Self::TimerLimit => "invalid timer delay",
            Self::Unanswered => "no call answered since the last pass",
            Self::Busy => "cell runs a host call",
            Self::OwnershipLost => "workspace ownership lost",
            Self::Storage => "storage failed",
            Self::Uncertain => "storage outcome uncertain",
            Self::Corrupt => "corrupt workspace",
            Self::Unsupported => "unsupported cell operation",
        })
    }
}

impl std::error::Error for Error {}

/// Reads one event in the core's JSON form.
pub(crate) fn event(item: &Value) -> Option<Event> {
    let text = |key: &str| {
        item.get(key)
            .and_then(Value::as_str)
            .unwrap_or_default()
            .to_owned()
    };
    Some(match item.get("type")?.as_str()? {
        "tool" | "timer" => Event::Call(serde_json::from_value(item.clone()).ok()?),
        "text" | "image" | "audio" => Event::Output(run::output(item)?),
        "store" => Event::Store {
            key: text("key"),
            value: item.get("value").cloned().unwrap_or_default(),
        },
        "timer-cleared" => Event::Cleared(u32::try_from(item.get("id")?.as_u64()?).ok()?),
        "message" => Event::Message {
            name: text("name"),
            data: item.get("data").cloned().unwrap_or_default(),
        },
        "log" => Event::Log(run::log(item)),
        "notice" => Event::Notice(text("text")),
        "yield" => Event::Yield,
        _ => return None,
    })
}

/// One step's report as the core writes it. Events and values stay raw until they are read.
#[derive(serde::Deserialize)]
struct Report<'a> {
    #[serde(borrow)]
    status: &'a str,
    #[serde(default)]
    removed: Option<Vec<usize>>,
    #[serde(borrow)]
    pending: Vec<&'a serde_json::value::RawValue>,
    #[serde(borrow)]
    events: Vec<&'a serde_json::value::RawValue>,
    #[serde(default, borrow)]
    value: Option<&'a serde_json::value::RawValue>,
    #[serde(default, borrow)]
    error: Option<&'a serde_json::value::RawValue>,
    #[serde(default, borrow)]
    limit: Option<&'a serde_json::value::RawValue>,
}

/// A call in the core's form, decoded without buffering the object to find its tag.
#[derive(serde::Deserialize)]
struct WireCall<'a> {
    #[serde(rename = "type", borrow)]
    kind: &'a str,
    id: u32,
    name: Option<String>,
    #[serde(default)]
    input: Value,
    #[serde(rename = "delayMs")]
    delay_ms: Option<u32>,
    #[serde(default)]
    omitted: bool,
    #[serde(rename = "operationId", default)]
    operation_id: String,
}

impl WireCall<'_> {
    fn call(raw: &serde_json::value::RawValue) -> Result<Call, Error> {
        let wire: WireCall<'_> =
            serde_json::from_str(raw.get()).map_err(|_| Error::InvalidReport)?;
        wire.into_call()
    }

    fn into_call(self) -> Result<Call, Error> {
        match (self.kind, self.name, self.delay_ms) {
            ("tool", Some(tool), None) => Ok(Call::Tool {
                id: self.id,
                tool,
                input: self.input,
                omitted: self.omitted,
                operation_id: self.operation_id,
            }),
            ("timer", None, Some(delay_ms)) => Ok(Call::Timer {
                id: self.id,
                delay_ms,
            }),
            _ => Err(Error::InvalidReport),
        }
    }
}

impl State {
    // Only the core decides which calls survive a step, including timer clears and restores.
    fn parse(bytes: &[u8], mut pending: Pending) -> Result<Self, Error> {
        if let Some(fresh) = fresh_calls(bytes) {
            if let Some(removed) = fresh.removed {
                pending.ordered.take();
                for index in removed {
                    pending
                        .slots
                        .get_mut(index)
                        .and_then(Option::take)
                        .ok_or(Error::InvalidReport)?;
                    pending.count -= 1;
                }
            } else {
                pending = Pending::default();
            }
            let mut events = Vec::with_capacity(fresh.calls.len());
            for call in fresh.calls {
                events.push(Event::Call(call.clone()));
                pending.slots.push(Some(call));
                pending.count += 1;
            }
            return Ok(Self {
                status: fresh.status,
                events,
                pending,
                error: None,
                value: None,
            });
        }
        let report: Report<'_> = serde_json::from_slice(bytes).map_err(|_| Error::InvalidReport)?;
        let decode = |raw: Option<&serde_json::value::RawValue>| {
            raw.map(|raw| serde_json::from_str::<Value>(raw.get()))
                .transpose()
                .map_err(|_| Error::InvalidReport)
        };
        let limit = decode(report.limit)?;
        let status = match report.status {
            "waiting" => Status::Waiting,
            "paused" => Status::Paused,
            "ok" => Status::Ok,
            _ if limit.is_some() => Status::Limited(run::limit(limit.as_ref())),
            _ => Status::Failed,
        };
        if let Some(removed) = report.removed {
            pending.ordered.take();
            for index in removed {
                pending
                    .slots
                    .get_mut(index)
                    .and_then(Option::take)
                    .ok_or(Error::InvalidReport)?;
                pending.count -= 1;
            }
        } else {
            pending = Pending::default();
        }
        let fresh = pending.slots.len();
        for raw in &report.pending {
            pending.slots.push(Some(WireCall::call(raw)?));
            pending.count += 1;
        }
        // Call events repeat the new pending calls byte for byte and in order, so each copies
        // the next one. Any other call decodes on its own.
        let mut next = 0;
        let mut events = Vec::with_capacity(report.events.len());
        for raw in &report.events {
            let text = raw.get();
            if text.starts_with(r#"{"type":"tool""#) || text.starts_with(r#"{"type":"timer""#) {
                let same = report.pending.get(next).is_some_and(|p| p.get() == text);
                let call = match same.then(|| pending.slots.get(fresh + next)).flatten() {
                    Some(Some(call)) => {
                        next += 1;
                        call.clone()
                    }
                    _ => WireCall::call(raw)?,
                };
                events.push(Event::Call(call));
            } else if let Some(event) = decode(Some(raw))?.as_ref().and_then(event) {
                events.push(event);
            }
        }
        Ok(Self {
            status,
            events,
            pending,
            error: decode(report.error)?.map(|error| run::failure(Some(&error))),
            value: decode(report.value)?,
        })
    }
}

/// A report whose events are exactly its new pending calls, as a stop that only settles or
/// issues calls writes it.
struct Fresh {
    status: Status,
    /// The retired slots, or `None` when the new calls replace every slot.
    removed: Option<Vec<usize>>,
    calls: Vec<Call>,
}

/// Reads a report written exactly as the core writes one when its event list repeats its new
/// pending list byte for byte, decoding each call once. `None` sends any other report to the
/// full parse.
fn fresh_calls(bytes: &[u8]) -> Option<Fresh> {
    const EVENTS: &[u8] = br#"],"events":["#;
    let rest = bytes.strip_prefix(br#"{"status":""#)?;
    let (status, rest) = if let Some(rest) = rest.strip_prefix(br#"waiting","#) {
        (Status::Waiting, rest)
    } else {
        (Status::Paused, rest.strip_prefix(br#"paused","#)?)
    };
    let (removed, rest) = match rest.strip_prefix(br#""removed":["#) {
        Some(rest) => {
            let end = rest.iter().position(|&b| b == b']')?;
            let list = rest.get(..end)?;
            let mut removed = Vec::new();
            if !list.is_empty() {
                for item in list.split(|&b| b == b',') {
                    if item.is_empty() || item.len() > 9 || !item.iter().all(u8::is_ascii_digit) {
                        return None;
                    }
                    removed.push(item.iter().fold(0, |n, &d| n * 10 + usize::from(d - b'0')));
                }
            }
            (Some(removed), rest.get(end..)?.strip_prefix(b"],")?)
        }
        None => (None, rest),
    };
    // The rest reads `"pending":[P],"events":[P]}` with the same `P` twice.
    let body = rest.strip_prefix(br#""pending":["#)?.strip_suffix(b"]}")?;
    let size = body.len().checked_sub(EVENTS.len())? / 2;
    if size * 2 + EVENTS.len() != body.len() || body.get(size..size + EVENTS.len())? != EVENTS {
        return None;
    }
    let (calls, events) = (body.get(..size)?, body.get(size + EVENTS.len()..)?);
    if calls != events {
        return None;
    }
    let decoded = if calls.is_empty() {
        Vec::new()
    } else {
        // The list with its brackets sits just before the event list in the report.
        let start = bytes.len() - 2 - events.len() - EVENTS.len() - calls.len() - 1;
        let list = bytes.get(start..start + calls.len() + 2)?;
        if let Some(calls) = read_calls(list) {
            calls
        } else {
            let wires: Vec<WireCall<'_>> = serde_json::from_slice(list).ok()?;
            let mut calls = Vec::with_capacity(wires.len());
            for wire in wires {
                calls.push(wire.into_call().ok()?);
            }
            calls
        }
    };
    Some(Fresh {
        status,
        removed,
        calls: decoded,
    })
}

/// Reads a JSON string without escapes from `$bytes` as `(String, rest)`, or returns `None` from
/// the enclosing function. A macro keeps it inline in the report parse, which the host already
/// runs hot, so a Wasm host compiles no new function for it.
macro_rules! read_str {
    ($bytes:expr) => {{
        let rest = $bytes.strip_prefix(b"\"")?;
        let end = rest
            .iter()
            .position(|&b| b == b'"' || b == b'\\' || b < 0x20)?;
        let (text, rest) = rest.split_at_checked(end)?;
        let rest = rest.strip_prefix(b"\"")?;
        (std::str::from_utf8(text).ok()?.to_owned(), rest)
    }};
}

/// Reads a call list exactly as the core's `writeCall` writes it, so only each input goes
/// through serde. `None` sends other bytes, such as a name with an escape, to the derive.
fn read_calls(list: &[u8]) -> Option<Vec<Call>> {
    let mut rest = list.strip_prefix(b"[")?;
    let mut calls = Vec::new();
    // Each pass consumes at least one byte, so the list's length bounds the loop.
    for _ in 0..list.len() {
        let (call, after) = read_call(rest)?;
        calls.push(call);
        match after.split_first()? {
            (b',', next) => rest = next,
            (b']', []) => return Some(calls),
            _ => return None,
        }
    }
    None
}

/// One call of `read_calls` and the bytes after it.
fn read_call(bytes: &[u8]) -> Option<(Call, &[u8])> {
    if let Some(rest) = bytes.strip_prefix(br#"{"type":"timer","id":"#) {
        let (id, rest) = read_u32(rest)?;
        let (delay_ms, rest) = read_u32(rest.strip_prefix(br#","delayMs":"#)?)?;
        return Some((Call::Timer { id, delay_ms }, rest.strip_prefix(b"}")?));
    }
    let (id, rest) = read_u32(bytes.strip_prefix(br#"{"type":"tool","id":"#)?)?;
    let (tool, rest) = read_str!(rest.strip_prefix(br#","name":"#)?);
    let rest = rest.strip_prefix(br#","input":"#)?;
    let mut stream = serde_json::Deserializer::from_slice(rest).into_iter::<Value>();
    let input = stream.next()?.ok()?;
    let rest = rest.get(stream.byte_offset()..)?;
    let (omitted, rest) = match rest.strip_prefix(br#","omitted":true"#) {
        Some(rest) => (true, rest),
        None => (false, rest),
    };
    let (operation_id, rest) = match rest.strip_prefix(br#","operationId":"#) {
        Some(rest) => read_str!(rest),
        None => (String::new(), rest),
    };
    let call = Call::Tool {
        id,
        tool,
        input,
        omitted,
        operation_id,
    };
    Some((call, rest.strip_prefix(b"}")?))
}

/// A decimal `u32` as the core prints one, and the bytes after it.
fn read_u32(bytes: &[u8]) -> Option<(u32, &[u8])> {
    let digits = bytes
        .iter()
        .take(11)
        .take_while(|b| b.is_ascii_digit())
        .count();
    let (text, rest) = bytes.split_at_checked(digits)?;
    if text.is_empty() || text.len() > 10 || (text.len() > 1 && text.starts_with(b"0")) {
        return None;
    }
    let n = text
        .iter()
        .fold(0_u64, |n, &d| n * 10 + u64::from(d - b'0'));
    Some((u32::try_from(n).ok()?, rest))
}

/// Sets one field of a JSON object. Other values stay unchanged.
pub(crate) fn set(json: &mut Value, key: &str, value: impl Into<Value>) {
    if let Some(fields) = json.as_object_mut() {
        fields.insert(key.to_owned(), value.into());
    }
}

/// Cell options in the core's form, written once. The tools borrow the host's encoding, and
/// empty fields stay off the wire, where the core reads the same defaults.
fn spawn_json(options: SpawnOptions<'_>) -> Result<String, Error> {
    #[derive(serde::Serialize)]
    #[serde(rename_all = "camelCase")]
    struct Spawn<'a> {
        #[serde(skip_serializing_if = "Option::is_none")]
        all_tools: Option<&'a serde_json::value::RawValue>,
        #[serde(skip_serializing_if = "Vec::is_empty")]
        answers: Vec<Answer>,
        #[serde(skip_serializing_if = "Option::is_none")]
        bytes: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        context: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        deterministic: Option<Value>,
        #[serde(skip_serializing_if = "Option::is_none")]
        id: Option<String>,
        limits: Value,
        #[serde(skip_serializing_if = "Option::is_none")]
        storage_bytes: Option<u32>,
        #[serde(skip_serializing_if = "Stored::is_empty")]
        stored: Stored,
        #[serde(skip_serializing_if = "Option::is_none")]
        timers: Option<&'static str>,
        #[serde(skip_serializing_if = "Option::is_none")]
        typescript: Option<bool>,
    }
    serde_json::to_string(&Spawn {
        all_tools: options.all_tools,
        answers: options.answers,
        bytes: (!options.bytes.is_empty()).then(|| sandbox::handles(&options.bytes)),
        context: options.context,
        deterministic: options
            .deterministic
            .map(|seeded| json!({ "seed": seeded.seed, "startedAt": seeded.started_at })),
        id: options.id,
        limits: sandbox::cell_limits(options.limits),
        storage_bytes: options.storage_bytes,
        stored: options.stored,
        timers: matches!(options.timers, Timers::Manual).then_some("manual"),
        typescript: options.typescript,
    })
    .map_err(|_| Error::InvalidJson)
}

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
        let job = self.view.handle.spawn(source, &spawn_json(options)?)?;
        Cell::new(job, Arc::clone(&self.view.shared))
    }

    /// Discard a previous cell, then spawn a new one. The new cell takes the previous cell's
    /// memory when their limits and image match, and the core resets its realm either way.
    ///
    /// # Errors
    /// Returns an error on allocation or report decoding failure.
    pub fn spawn_reusing(
        &self,
        source: &str,
        options: SpawnOptions<'_>,
        previous: Option<Cell>,
    ) -> Result<Cell, Error> {
        let job = self.view.handle.spawn_reusing(
            source,
            &spawn_json(options)?,
            previous.map(|cell| cell.job),
        )?;
        Cell::new(job, Arc::clone(&self.view.shared))
    }

    /// Restore under the machine's limits and grants. No outstanding call runs again.
    /// Raw snapshots omit host restrictions. Restore with the same or narrower grants.
    /// The first wait reports the values the cell stored before the snapshot as store events,
    /// and the cell keeps waiting when nothing is pending, as under [`Timers::Manual`].
    ///
    /// # Errors
    /// Returns [`Error::Restore`] for invalid snapshots and [`Error::Limit`] for insufficient heap
    /// space.
    pub fn restore(&self, snapshot: &[u8]) -> Result<Cell, Error> {
        self.restore_with_limits(snapshot, Limits::default())
    }

    /// Restore a clean wait without running tools or repeating events.
    ///
    /// # Errors
    /// Returns an error if the checkpoint, workspace, image or grants do not match.
    pub fn restore_checkpoint(&self, bytes: &[u8], replies: &[Reply]) -> Result<Cell, Error> {
        let job = self.view.handle.restore_checkpoint("js", bytes, replies)?;
        Cell::new(job, Arc::clone(&self.view.shared))
    }

    /// Restore with a heap size and tighter budgets within the tool's ceilings. Fields at their
    /// defaults inherit the tool's.
    ///
    /// # Errors
    /// Returns [`Error::Restore`] for invalid snapshots and [`Error::Limit`] for insufficient heap
    /// space.
    pub fn restore_with_limits(&self, snapshot: &[u8], limits: Limits) -> Result<Cell, Error> {
        let options = json!({ "limits": sandbox::cell_limits(limits) }).to_string();
        let job = self.view.handle.restore(snapshot, &options)?;
        Cell::new(job, Arc::clone(&self.view.shared))
    }
}

/// An independent cell. Dropping the cell releases all native memory, even at a pause.
pub struct Cell {
    job: native::Job,
    shared: Arc<sandbox::Shared>,
    /// The core's state as of the last call, which the borrows below read.
    state: State,
}

impl Cell {
    fn new(job: native::Job, shared: Arc<sandbox::Shared>) -> Result<Self, Error> {
        let state = State::parse(&job.delta()?, Pending::default())?;
        Ok(Self { job, shared, state })
    }

    fn refresh(&mut self) -> Result<&State, Error> {
        self.state = State::parse(&self.job.delta()?, std::mem::take(&mut self.state.pending))?;
        Ok(&self.state)
    }

    /// Move out the answers settled since the last take, oldest first, including the loop's and
    /// those a replay settled. Empty unless the cell is deterministic.
    pub fn take_answers(&mut self) -> Vec<Answer> {
        serde_json::from_value(self.job.answers()).unwrap_or_default()
    }

    /// Borrow the last stop until the next step.
    pub const fn state(&self) -> &State {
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
        self.settle_at(id, &value.into().to_string(), false, None)
    }

    /// Reject a tool promise with an error inside the cell.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn reject(&mut self, id: u32, reason: impl Into<Value>) -> Result<&State, Error> {
        self.settle_at(id, &reason.into().to_string(), true, None)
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
        self.settle_at(id, value.get(), failed, None)
    }

    // A rejection's reason reaches the guest as its message: a string as written, other JSON
    // as its text.
    fn settle_at(
        &mut self,
        id: u32,
        value: &str,
        failed: bool,
        now: Option<f64>,
    ) -> Result<&State, Error> {
        if failed {
            let message = match serde_json::from_str::<Value>(value) {
                Ok(Value::String(text)) => text,
                _ => value.to_owned(),
            };
            self.job.reject(id, &message, now)?;
        } else {
            self.job.resolve(id, value, now)?;
        }
        self.refresh()
    }

    /// Resume execution for one slice.
    ///
    /// # Errors
    /// Returns an error outside a pause or on an invalid report.
    pub fn proceed(&mut self) -> Result<&State, Error> {
        self.job.proceed()?;
        self.refresh()
    }

    /// Copy a clean wait, including accumulated results and unread answers.
    /// Authenticate the bytes before restoring them.
    ///
    /// # Errors
    /// Returns an error outside a wait from `next`, on mounts or on storage failure.
    pub fn checkpoint(&mut self) -> Result<Vec<u8>, Error> {
        self.job.checkpoint()
    }

    /// Return the raw portable snapshot of a waiting or paused cell.
    ///
    /// # Errors
    /// Returns [`Error::NotPaused`] after termination and [`Error::Limit`] when the snapshot
    /// exceeds 8 MiB.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, Error> {
        self.job.snapshot()
    }

    /// Run the sandbox's tools and timers until every pending call is the host's, then borrow
    /// the state, or return `None` once the cell ends. No supplied call runs between returns, so
    /// a snapshot after `next` holds none. Settle at least one call before the next `next`, or
    /// it returns [`Error::Unanswered`]. The events gather every report since the last return.
    ///
    /// # Errors
    /// Returns an error on close, an unanswered pass or an invalid report.
    pub async fn next(&mut self) -> Result<Option<&State>, Error> {
        if self.job.result().is_some() {
            return Ok(None);
        }
        let stop = run::drive(&self.job, &self.shared, |_| (), None).await;
        match stop {
            Ok(run::Stop::Idle) => self.refresh().map(Some),
            Ok(run::Stop::Done(_)) => Ok(None),
            Err(RunError::Host(sandbox::HostError::Driver(error))) => Err(error),
            Err(RunError::Host(sandbox::HostError::Storage)) => Err(Error::Storage),
            Err(RunError::Host(sandbox::HostError::Corrupt)) => Err(Error::Corrupt),
            Err(RunError::Host(sandbox::HostError::Uncertain)) => Err(Error::Uncertain),
            Err(RunError::Host(sandbox::HostError::OwnershipLost)) => Err(Error::OwnershipLost),
            Err(RunError::Host(sandbox::HostError::Unsupported)) => Err(Error::Unsupported),
            Err(RunError::Host(sandbox::HostError::Limit)) => Err(Error::Limit),
            Err(RunError::Cancelled { .. }) => Err(Error::Canceled),
            Err(_) => Err(Error::Closed),
        }
    }

    /// Return the outcome once [`Cell::next`] returns `None`, as an automatic run returns it.
    /// Every later call returns the same outcome.
    pub fn result(&mut self) -> Option<Result<Run, RunError>> {
        self.job.result().map(|result| run::outcome(&result))
    }
}
