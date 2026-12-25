//! Executor-independent host loop over a core job. The core runs everything it can, and each
//! work item it reports runs here as a future whose reply settles its token.
use crate::{
    Error, Event, Failure, Log, LogLevel, Output, Stored, TurnOptions, Value,
    native::Job,
    runtime::{HostError, Invocation, Limit, Shared},
};
use std::{
    collections::{BTreeMap, VecDeque},
    future::{Future, poll_fn},
    pin::Pin,
    sync::{
        Arc, LazyLock,
        mpsc::{RecvTimeoutError, SyncSender, TrySendError, sync_channel},
    },
    task::{Context, Poll, Waker},
    thread,
    time::{Duration, Instant},
};

/// An action rejection. The guest receives the message verbatim, so omit private host details.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActionError(pub(crate) String);

impl From<String> for ActionError {
    fn from(message: String) -> Self {
        Self(message)
    }
}

impl From<&str> for ActionError {
    fn from(message: &str) -> Self {
        Self(message.into())
    }
}

impl std::fmt::Display for ActionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ActionError {}

/// An action resolves with JSON or rejects with a message. Cancellation drops the future.
pub(crate) type ActionFuture = Pin<Box<dyn Future<Output = Result<Value, ActionError>> + Send>>;
/// A synchronous callback for one effect.
pub type EventHandler<'a> = Box<dyn FnMut(&Event) + Send + 'a>;

/// Inputs and callbacks for an automatic run.
#[derive(Default)]
pub struct ExecOptions<'a> {
    /// Inputs for the session turn.
    /// The automatic driver uses 10,000 fuel per slice when `slice` is zero.
    pub spawn: TurnOptions,
    /// Keep only these tools for the session turn. The list must include `js`.
    pub tools: Option<Vec<String>>,
    /// Observe each effect once in emission order.
    pub on_event: Option<EventHandler<'a>>,
    /// Completing this future interrupts a wait or the next slice with `Error::Canceled`.
    pub cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
}

impl<'a> ExecOptions<'a> {
    /// Erase TypeScript types for this turn, or parse plain JavaScript with `false`.
    #[must_use]
    pub const fn typescript(mut self, typescript: bool) -> Self {
        self.spawn.typescript = Some(typescript);
        self
    }

    /// Observe each effect as the turn runs.
    #[must_use]
    pub fn on_event(mut self, handler: impl FnMut(&Event) + Send + 'a) -> Self {
        self.on_event = Some(Box::new(handler));
        self
    }
}

/// A run that finished normally.
#[derive(Debug, Clone, PartialEq)]
pub struct Run {
    /// Text, images and audio in emission order.
    pub output: Vec<Output>,
    /// `console` lines in order. They share the output budget and never enter `output`.
    pub logs: Vec<Log>,
    /// Only this turn's writes, with the last value for each key. Empty outside sessions.
    pub stored: Stored,
    /// The top-level `return` value, or else the last expression statement's. `None` when
    /// the script produced no value JSON can represent, such as `undefined` or a function.
    pub value: Option<Value>,
}

/// A run that did not finish normally. Every guest stop keeps the output emitted before it.
#[derive(Debug, PartialEq)]
pub enum RunError {
    /// An uncaught guest exception or a syntax error.
    Failed {
        /// The exception text and its stack frames.
        error: Failure,
        /// Output before the failure.
        output: Vec<Output>,
        /// `console` lines before the failure.
        logs: Vec<Log>,
        /// This session turn's writes before the failure. Empty elsewhere. Boxed, since an
        /// ordered map would make every `Result` with this error large.
        stored: Box<Stored>,
    },
    /// The guest called a tool outside its grants.
    Denied {
        /// The call name, such as `fs.readText` or `js.exec`.
        tool: String,
        /// Output before the call.
        output: Vec<Output>,
        /// `console` lines before the call.
        logs: Vec<Log>,
        /// This session turn's writes before the call. Empty elsewhere. Boxed, since an
        /// ordered map would make every `Result` with this error large.
        stored: Box<Stored>,
    },
    /// The run reached a resource ceiling.
    Limited {
        /// The exhausted resource.
        limit: Limit,
        /// Output before the stop.
        output: Vec<Output>,
        /// `console` lines before the stop.
        logs: Vec<Log>,
        /// This session turn's writes before the stop. Empty elsewhere. Boxed, since an
        /// ordered map would make every `Result` with this error large.
        stored: Box<Stored>,
    },
    /// Caller cancellation, revocation or owner close. The output and logs are always empty.
    Cancelled {
        /// Empty, since a cancelled run reports no output.
        output: Vec<Output>,
        /// Empty, since a cancelled run reports no logs.
        logs: Vec<Log>,
    },
    /// Admission or host failure before or outside the guest.
    Host(HostError),
}

impl RunError {
    /// Borrow the output emitted before the stop. Host failures have none.
    pub fn output(&self) -> &[Output] {
        match self {
            Self::Failed { output, .. }
            | Self::Denied { output, .. }
            | Self::Limited { output, .. }
            | Self::Cancelled { output, .. } => output,
            Self::Host(_) => &[],
        }
    }

    /// Borrow the `console` lines emitted before the stop. Host failures have none.
    pub fn logs(&self) -> &[Log] {
        match self {
            Self::Failed { logs, .. }
            | Self::Denied { logs, .. }
            | Self::Limited { logs, .. }
            | Self::Cancelled { logs, .. } => logs,
            Self::Host(_) => &[],
        }
    }

    /// Borrow this session turn's writes before the stop. Cancellations and host failures have none.
    pub fn stored(&self) -> &Stored {
        static EMPTY: LazyLock<Stored> = LazyLock::new(Stored::new);
        match self {
            Self::Failed { stored, .. }
            | Self::Denied { stored, .. }
            | Self::Limited { stored, .. } => stored,
            Self::Cancelled { .. } | Self::Host(_) => &EMPTY,
        }
    }
}

impl std::fmt::Display for RunError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::Failed { error, .. } => write!(f, "run failed: {}", error.message),
            Self::Denied { tool, .. } => write!(f, "tool denied: {tool}"),
            Self::Limited { limit, .. } => write!(f, "run limited: {}", limit.name()),
            Self::Cancelled { .. } => f.write_str("run cancelled"),
            Self::Host(error) => error.fmt(f),
        }
    }
}

impl std::error::Error for RunError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Host(error) => Some(error),
            _ => None,
        }
    }
}

impl From<HostError> for RunError {
    fn from(error: HostError) -> Self {
        Self::Host(error)
    }
}

/// Cancellation and an oversized report keep their guest meaning. Other errors are host errors.
impl From<Error> for RunError {
    fn from(error: Error) -> Self {
        match error {
            Error::Canceled => Self::Cancelled {
                output: vec![],
                logs: vec![],
            },
            Error::ReportLimit => Self::Limited {
                stored: Box::default(),
                limit: Limit::OutputBytes,
                output: vec![],
                logs: vec![],
            },
            other => Self::Host(HostError::Driver(other)),
        }
    }
}

fn text(value: Option<&Value>) -> String {
    value.and_then(Value::as_str).unwrap_or_default().to_owned()
}

/// Reads one output item in the core's JSON form.
pub(crate) fn output(item: &Value) -> Option<Output> {
    Some(match item.get("type")?.as_str()? {
        "text" => Output::Text(text(item.get("text"))),
        "image" => Output::Image {
            data_url: text(item.get("dataUrl")),
            detail: item
                .get("detail")
                .and_then(Value::as_str)
                .unwrap_or("auto")
                .to_owned(),
        },
        "audio" => Output::Audio {
            data_url: text(item.get("dataUrl")),
        },
        _ => return None,
    })
}

/// Reads one `console` line in the core's JSON form.
pub(crate) fn log(item: &Value) -> Log {
    let level = match item.get("level").and_then(Value::as_str) {
        Some("debug") => LogLevel::Debug,
        Some("error") => LogLevel::Error,
        Some("info") => LogLevel::Info,
        Some("warn") => LogLevel::Warn,
        _ => LogLevel::Log,
    };
    Log {
        level,
        text: text(item.get("text")),
    }
}

/// Reads a guest exception in the core's JSON form.
pub(crate) fn failure(item: Option<&Value>) -> Failure {
    Failure {
        message: text(item.and_then(|e| e.get("message"))),
        stack: item
            .and_then(|e| e.get("stack"))
            .and_then(Value::as_str)
            .map(str::to_owned),
    }
}

/// Reads the resource name the core reports.
pub(crate) fn limit(name: Option<&Value>) -> Limit {
    match name.and_then(Value::as_str) {
        Some("memoryBytes") => Limit::MemoryBytes,
        Some("operations") => Limit::Operations,
        Some("outputBytes") => Limit::OutputBytes,
        _ => Limit::Fuel,
    }
}

fn list<T>(value: Option<&Value>, read: impl Fn(&Value) -> Option<T>) -> Vec<T> {
    value
        .and_then(Value::as_array)
        .map(|items| items.iter().filter_map(read).collect())
        .unwrap_or_default()
}

/// Splits the core's result into a run or its stop.
pub(crate) fn outcome(result: &Value) -> Result<Run, RunError> {
    let output = list(result.get("output"), self::output);
    let logs = list(result.get("logs"), |item| Some(log(item)));
    let stored: Stored = result
        .get("stored")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    match result.get("status").and_then(Value::as_str) {
        Some("ok") => Ok(Run {
            output,
            logs,
            stored,
            value: result.get("value").cloned(),
        }),
        Some("failed") => Err(RunError::Failed {
            error: failure(result.get("error")),
            output,
            logs,
            stored: Box::new(stored),
        }),
        Some("denied") => Err(RunError::Denied {
            tool: text(result.get("tool")),
            output,
            logs,
            stored: Box::new(stored),
        }),
        Some("limited") => Err(RunError::Limited {
            limit: limit(result.get("limit")),
            output,
            logs,
            stored: Box::new(stored),
        }),
        _ => Err(RunError::Cancelled {
            output: vec![],
            logs: vec![],
        }),
    }
}

/// Where a drive stopped.
pub(crate) enum Stop {
    /// The job ended with this result.
    Done(Value),
    /// Only the host's own calls remain. `zembed_job_state` reports the pass.
    Idle,
}

type Reply = Pin<Box<dyn Future<Output = String> + Send>>;

/// The work a job reported and has not settled.
#[derive(Default)]
struct Work {
    replies: BTreeMap<u64, Reply>,
    timers: BTreeMap<u64, Instant>,
    ready: VecDeque<(u64, String)>,
    alarm: Option<SyncSender<(Instant, Waker)>>,
}

impl Work {
    fn start(&mut self, item: &Value, shared: &Arc<Shared>, owner: &Arc<crate::native::Owner>) {
        let token = item
            .get("token")
            .and_then(Value::as_u64)
            .unwrap_or_default();
        match item.get("type").and_then(Value::as_str) {
            Some("timer") => {
                let delay = item
                    .get("delayMs")
                    .and_then(Value::as_u64)
                    .unwrap_or_default();
                self.timers
                    .insert(token, Instant::now() + Duration::from_millis(delay));
            }
            // A load settles as a timer once every answer a backend owes has landed.
            Some("load") => {
                let owner = Arc::clone(owner);
                self.replies.insert(
                    token,
                    Box::pin(async move {
                        owner.loaded().await;
                        "{\"fired\":true}".to_owned()
                    }),
                );
            }
            Some("fetch") => {
                let url = text(item.get("url"));
                self.replies.insert(token, fetch(shared, url));
            }
            _ => {
                let reply = match Invocation::adopt(item, shared, owner) {
                    Some((name, invocation, input)) => shared.run(&name, invocation, input),
                    None => Box::pin(std::future::ready("{\"failed\":true}".to_owned())),
                };
                self.replies.insert(token, reply);
            }
        }
    }

    fn poll(&mut self, cx: &mut Context<'_>) -> Poll<Result<(u64, String), Error>> {
        // Poll the whole batch even when the first reply is ready, so every call starts.
        self.replies
            .retain(|&token, reply| match reply.as_mut().poll(cx) {
                Poll::Pending => true,
                Poll::Ready(text) => {
                    self.ready.push_back((token, text));
                    false
                }
            });
        if let Some(reply) = self.ready.pop_front() {
            return Poll::Ready(Ok(reply));
        }
        let Some((&token, &due)) = self.timers.iter().min_by_key(|entry| entry.1) else {
            return Poll::Pending;
        };
        if due <= Instant::now() {
            self.timers.remove(&token);
            return Poll::Ready(Ok((token, "{\"fired\":true}".to_owned())));
        }
        if self.alarm.is_none() {
            let Ok(sender) = alarm() else {
                return Poll::Ready(Err(Error::Timer));
            };
            self.alarm = Some(sender);
        }
        let Some(sender) = &self.alarm else {
            return Poll::Ready(Err(Error::Timer));
        };
        match sender.try_send((due, cx.waker().clone())) {
            Ok(()) => Poll::Pending,
            Err(TrySendError::Full(_)) => {
                cx.waker().wake_by_ref();
                Poll::Pending
            }
            Err(TrySendError::Disconnected(_)) => Poll::Ready(Err(Error::Timer)),
        }
    }
}

fn fetch(shared: &Shared, url: String) -> Reply {
    let Some(transport) = shared.transport() else {
        return Box::pin(std::future::ready("{\"unsupported\":true}".to_owned()));
    };
    let sending = transport(crate::net::Request { url });
    Box::pin(async move {
        match sending.await {
            Ok(response) => serde_json::json!({
                "status": response.status,
                "location": response.location.unwrap_or_default(),
                "body": crate::base64(&response.body),
            })
            .to_string(),
            Err(error) => serde_json::json!({ "status": 0, "message": error.0 }).to_string(),
        }
    })
}

/// Drives a job until it ends or, with `idle`, until only the host's calls remain. Events
/// reach `on_event` in order. Close and revocation wake the wait, and the next step ends the
/// job. Completing `cancel` drops the work in flight.
pub(crate) async fn drive(
    job: &Job,
    shared: &Arc<Shared>,
    mut on_event: impl FnMut(Event),
    mut cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + '_>>>,
) -> Result<Stop, RunError> {
    let mut work = Work::default();
    let mut seen = shared.generation();
    // A signal that is already complete stops the job before it emits an event or starts work.
    // The core ends an exec run with its cancelled result, and another job stops here.
    let mut stopped = false;
    if let Some(signal) = &mut cancel
        && signal
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
            .is_ready()
    {
        if job.cancel().is_err() {
            return Err(Error::Canceled.into());
        }
        stopped = true;
    }
    loop {
        let step = job.step()?;
        for event in step
            .get("events")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            if let Some(event) = crate::event(event) {
                on_event(event);
            }
        }
        for item in step
            .get("work")
            .and_then(Value::as_array)
            .into_iter()
            .flatten()
        {
            work.start(item, shared, &job.owner);
        }
        match step.get("progress").and_then(Value::as_str) {
            Some("done") => return Ok(Stop::Done(step.get("result").cloned().unwrap_or_default())),
            Some("idle") if step.get("state").is_some() => {
                return Ok(Stop::Idle);
            }
            _ => (),
        }
        // Return control between steps, so a slice loop never starves the executor.
        let slice = step.get("progress").and_then(Value::as_str) == Some("slice");
        let mut yielded = false;
        let mut fired = false;
        let next = poll_fn(|cx| {
            if !stopped
                && let Some(signal) = &mut cancel
                && signal.as_mut().poll(cx).is_ready()
            {
                fired = true;
                return Poll::Ready(Ok(None));
            }
            if slice {
                if yielded {
                    return Poll::Ready(Ok(None));
                }
                yielded = true;
                cx.waker().wake_by_ref();
                return Poll::Pending;
            }
            // A close or revocation wakes the wait, so the next step reports the end.
            if shared.watch(cx.waker()) != seen {
                return Poll::Ready(Ok(None));
            }
            work.poll(cx).map(|reply| reply.map(Some))
        })
        .await?;
        // A run the core cancels reports its cancelled result on the next step.
        if fired {
            if job.cancel().is_err() {
                return Err(Error::Canceled.into());
            }
            stopped = true;
        }
        seen = shared.generation();
        if let Some((token, reply)) = next {
            job.settle(token, &reply)?;
        }
    }
}

/// One lazy sleeper per run, not one thread per timeout. Drop the sender to stop it.
fn alarm() -> std::io::Result<SyncSender<(Instant, Waker)>> {
    let (tx, rx) = sync_channel::<(Instant, Waker)>(1);
    thread::Builder::new().spawn(move || {
        while let Ok((mut due, mut waker)) = rx.recv() {
            loop {
                match rx.recv_timeout(due.saturating_duration_since(Instant::now())) {
                    Ok(next) => (due, waker) = next,
                    Err(RecvTimeoutError::Timeout) => {
                        waker.wake();
                        break;
                    }
                    Err(RecvTimeoutError::Disconnected) => return,
                }
            }
        }
    })?;
    Ok(tx)
}
