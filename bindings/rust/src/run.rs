//! Executor-independent host loop. Poll concurrent actions and deliver one reply at each wait.
use crate::{
    Call, Cell, Error, Event, Failure, Output, Status, Stored, Timers, TurnOptions, Value,
    sandbox::{Driver, HostError, Limit, Stop},
};
use serde_json::value::RawValue;
use std::{
    collections::{BTreeMap, VecDeque},
    future::{Future, poll_fn},
    pin::{Pin, pin},
    sync::mpsc::{RecvTimeoutError, SyncSender, TrySendError, sync_channel},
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
/// A dispatched call replies with serialized JSON, which keeps the key order of a nested run.
pub(crate) type Dispatched =
    Pin<Box<dyn Future<Output = Result<Box<RawValue>, ActionError>> + Send>>;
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
    /// Text and images in emission order.
    pub output: Vec<Output>,
    /// Only this turn's writes, with the last value for each key. Empty outside sessions.
    pub stored: Stored,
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
        /// This session turn's writes before the failure. Empty elsewhere.
        stored: Stored,
    },
    /// The guest called a tool outside its grants.
    Denied {
        /// The call name, such as `fs.readText`, `js.exec` or `setTimeout`.
        tool: String,
        /// Output before the call.
        output: Vec<Output>,
        /// This session turn's writes before the call. Empty elsewhere.
        stored: Stored,
    },
    /// The run reached a resource ceiling.
    Limited {
        /// The exhausted resource.
        limit: Limit,
        /// Output before the stop.
        output: Vec<Output>,
        /// This session turn's writes before the stop. Empty elsewhere.
        stored: Stored,
    },
    /// Caller cancellation, revocation or owner close. The output is always empty.
    Cancelled {
        /// Empty, since a cancelled run reports no output.
        output: Vec<Output>,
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
            | Self::Cancelled { output } => output,
            Self::Host(_) => &[],
        }
    }

    /// Borrow this session turn's writes before the stop. Cancellations and host failures have none.
    pub fn stored(&self) -> &Stored {
        static EMPTY: Stored = Stored::new();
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
            Error::Canceled => Self::Cancelled { output: vec![] },
            Error::ReportLimit => Self::Limited {
                stored: Stored::new(),
                limit: Limit::OutputBytes,
                output: vec![],
            },
            other => Self::Host(HostError::Driver(other)),
        }
    }
}

pub(crate) async fn interrupt(
    mut cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + '_>>>,
    future: impl Future<Output = Result<Run, RunError>>,
) -> Result<Run, RunError> {
    let mut run = pin!(future);
    poll_fn(|cx| {
        if let Some(signal) = &mut cancel {
            if signal.as_mut().poll(cx).is_ready() {
                return Poll::Ready(Err(Error::Canceled.into()));
            }
        }
        run.as_mut().poll(cx)
    })
    .await
}

impl Driver {
    pub(crate) async fn drive(
        &mut self,
        cell: &mut Cell,
        mut options: ExecOptions<'_>,
        mut listeners: Option<&mut crate::listeners::Listeners>,
    ) -> Result<Run, RunError> {
        let mut result = Run {
            output: vec![],
            stored: Stored::new(),
        };
        let mut work = Work::default();
        loop {
            // Keep the prefix before a refusal. Dispatch only after the whole report passes.
            for event in cell.state.events.drain(..) {
                if let Event::Call(call) = &event
                    && cell.state.pending.len() <= 256
                    && !self.admit(call)
                {
                    return Err(self.stopped(result.output, result.stored));
                }
                if let Some(listeners) = listeners.as_deref_mut() {
                    listeners.emit(&event);
                }
                if let Some(notify) = &mut options.on_event {
                    notify(&event);
                }
                match event {
                    Event::Output(item) => {
                        let size = match &item {
                            Output::Text(text) => text.len(),
                            Output::Image { data_url, .. } => data_url.len(),
                        };
                        if !self.output(size.max(1) as u64) {
                            self.stop = Some(Stop::Limited(Limit::OutputBytes));
                            return Err(self.stopped(result.output, result.stored));
                        }
                        result.output.push(item);
                    }
                    Event::Store { key, value } => {
                        result.stored.insert(key, value);
                    }
                    // Messages share the output budget but never enter the result.
                    Event::Message { name, data } => {
                        let size = name.len() + data.to_string().len();
                        if !self.output(size.max(1) as u64) {
                            self.stop = Some(Stop::Limited(Limit::OutputBytes));
                            return Err(self.stopped(result.output, result.stored));
                        }
                    }
                    _ => (),
                }
            }
            let status = cell.state.status;
            match status {
                Status::Ok => return Ok(result),
                Status::Failed => {
                    return Err(RunError::Failed {
                        error: cell.state.error.take().unwrap_or_else(|| {
                            Failure::from("The cell failed without a diagnostic.".to_owned())
                        }),
                        output: result.output,
                        stored: result.stored,
                    });
                }
                Status::Limited(limit) => {
                    return Err(RunError::Limited {
                        limit,
                        output: result.output,
                        stored: result.stored,
                    });
                }
                Status::Waiting | Status::Paused => (),
            }
            // Return control between steps even when every action resolves immediately.
            let mut yielded = false;
            poll_fn(|cx| {
                if yielded {
                    return Poll::Ready(());
                }
                yielded = true;
                cx.waker().wake_by_ref();
                Poll::Pending
            })
            .await;
            if status == Status::Paused {
                cell.proceed()?;
                continue;
            }
            if cell.state.pending.len() > 256 {
                self.stop = Some(Stop::Limited(Limit::Operations));
                return Err(self.stopped(result.output, result.stored));
            }
            // Bare Wasm has no timer thread. The caller can settle timers through Cell.
            #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
            if cell
                .state
                .pending
                .iter()
                .any(|call| matches!(call, Call::Timer { .. }))
            {
                return Err(Error::Timer.into());
            }
            self.share(&mut cell.handle)?;
            work.dispatch(&cell.state.pending, self);
            let (id, reply) = poll_fn(|cx| {
                let reply = work.poll(cx);
                // Children run inside this poll. Deliver their messages before the next reply.
                for event in self.forwarded() {
                    if let Some(listeners) = listeners.as_deref_mut() {
                        listeners.emit(&event);
                    }
                    if let Some(notify) = &mut options.on_event {
                        notify(&event);
                    }
                }
                reply
            })
            .await?;
            match reply {
                Ok(value) => cell.settle_json(id, &value, false)?,
                Err(reason) => cell.reject(id, reason.0)?,
            };
        }
    }
}

type Reply = (u32, Result<Box<RawValue>, ActionError>);

/// A manual cell's `next` loop. Supplied calls run only inside a pass, so each return leaves
/// nothing in flight. The loop never lends the cell's budget, since a lending cell cannot
/// snapshot. A nested run takes its own budget from the sandbox's limits.
pub(crate) struct Loop {
    driver: Driver,
    work: Work,
    timers: Timers,
    output: Vec<Output>,
    stored: Stored,
    gathered: Vec<Event>,
    seen: u64,
    yielded: Option<u64>,
    ended: bool,
    pub(crate) result: Option<Result<Run, RunError>>,
}

impl Loop {
    pub(crate) fn new(driver: Driver, timers: Timers) -> Box<Self> {
        Box::new(Self {
            driver,
            work: Work::default(),
            timers,
            output: vec![],
            stored: Stored::new(),
            gathered: vec![],
            seen: 0,
            yielded: None,
            ended: false,
            result: None,
        })
    }

    /// Run supplied work until only the host's calls remain. False once the cell ends.
    pub(crate) async fn pass(&mut self, cell: &mut Cell) -> Result<bool, Error> {
        if self.ended {
            return Ok(false);
        }
        loop {
            if let Some(owner) = &cell.owner {
                owner.check()?;
            }
            if cell.steps != self.seen {
                self.seen = cell.steps;
                if !self.gather(cell) {
                    return Ok(self.end(cell));
                }
            }
            match cell.state.status {
                Status::Paused => {
                    cell.advance()?;
                    continue;
                }
                Status::Waiting => (),
                Status::Ok | Status::Failed | Status::Limited(_) => return Ok(self.end(cell)),
            }
            if cell.state.pending.len() > 256 {
                self.driver.stop = Some(Stop::Limited(Limit::Operations));
                return Ok(self.end(cell));
            }
            if !self
                .work
                .supply(&cell.state.pending, &mut self.driver, self.timers)
            {
                return Ok(self.end(cell));
            }
            if self.work.busy() {
                let (id, reply) = poll_fn(|cx| self.work.poll(cx)).await?;
                // Children's messages reach no listener here, so drop them.
                drop(self.driver.forwarded());
                match reply {
                    Ok(value) => cell.settle_inner(id, value.get(), false, None)?,
                    Err(reason) => {
                        let message = Value::from(reason.0).to_string();
                        cell.settle_inner(id, &message, true, None)?
                    }
                };
                continue;
            }
            // Only the host's calls remain. Each pass needs at least one answer.
            if self.yielded == Some(cell.settled) {
                return Err(Error::Unanswered);
            }
            self.yielded = Some(cell.settled);
            debug_assert!(!self.work.busy());
            cell.state.events = std::mem::take(&mut self.gathered);
            return Ok(true);
        }
    }

    fn gather(&mut self, cell: &mut Cell) -> bool {
        for event in cell.state.events.drain(..) {
            match &event {
                Event::Output(item) => {
                    let size = match item {
                        Output::Text(text) => text.len(),
                        Output::Image { data_url, .. } => data_url.len(),
                    };
                    if !self.driver.output(size.max(1) as u64) {
                        self.driver.stop = Some(Stop::Limited(Limit::OutputBytes));
                        return false;
                    }
                    self.output.push(item.clone());
                }
                Event::Store { key, value } => {
                    self.stored.insert(key.clone(), value.clone());
                }
                _ => (),
            }
            self.gathered.push(event);
        }
        true
    }

    fn end(&mut self, cell: &mut Cell) -> bool {
        self.ended = true;
        self.gathered.clear();
        let output = std::mem::take(&mut self.output);
        let stored = std::mem::take(&mut self.stored);
        self.result = Some(if self.driver.stop.is_some() {
            Err(self.driver.stopped(output, stored))
        } else {
            match cell.state.status {
                Status::Failed => Err(RunError::Failed {
                    error: cell.state.error.take().unwrap_or_else(|| {
                        Failure::from("The cell failed without a diagnostic.".to_owned())
                    }),
                    output,
                    stored,
                }),
                Status::Limited(limit) => Err(RunError::Limited {
                    limit,
                    output,
                    stored,
                }),
                _ => Ok(Run { output, stored }),
            }
        });
        false
    }
}

#[derive(Default)]
struct Work {
    actions: BTreeMap<u32, Dispatched>,
    ready: VecDeque<Reply>,
    timers: BTreeMap<u32, Instant>,
    alarm: Option<SyncSender<(Instant, Waker)>>,
}

impl Work {
    /// Start each supplied call once and schedule automatic timers. False on a refusal.
    fn supply(&mut self, pending: &[Call], run: &mut Driver, timers: Timers) -> bool {
        self.timers
            .retain(|id, _| pending.iter().any(|call| call.id() == *id));
        let now = std::cell::LazyCell::new(Instant::now);
        for call in pending {
            match call {
                Call::Tool {
                    id,
                    tool: name,
                    input,
                    ..
                } => {
                    if self.actions.contains_key(id)
                        || self.ready.iter().any(|(done, _)| done == id)
                        || !run.allows(name)
                    {
                        continue;
                    }
                    if !run.admit(call) {
                        return false;
                    }
                    self.actions.insert(*id, run.dispatch(name, *id, input));
                }
                Call::Timer { id, delay_ms } if timers == Timers::Auto => {
                    let delay = Duration::from_millis(u64::from(*delay_ms));
                    self.timers.entry(*id).or_insert(*now + delay);
                }
                Call::Timer { .. } => (),
            }
        }
        true
    }

    fn busy(&self) -> bool {
        !self.actions.is_empty() || !self.ready.is_empty() || !self.timers.is_empty()
    }

    fn dispatch(&mut self, pending: &[Call], run: &Driver) {
        self.timers
            .retain(|id, _| pending.iter().any(|call| call.id() == *id));
        let now = std::cell::LazyCell::new(Instant::now);
        for call in pending {
            match call {
                Call::Tool {
                    id,
                    tool: name,
                    input,
                    ..
                } => {
                    if self.ready.iter().any(|(completed, _)| completed == id) {
                        continue;
                    }
                    self.actions
                        .entry(*id)
                        .or_insert_with(|| run.dispatch(name, *id, input));
                }
                Call::Timer { id, delay_ms } => {
                    let delay = Duration::from_millis(u64::from(*delay_ms));
                    self.timers.entry(*id).or_insert(*now + delay);
                }
            }
        }
    }

    fn poll(&mut self, cx: &mut Context<'_>) -> Poll<Result<Reply, Error>> {
        // Start the entire batch even if the first future immediately returns a value.
        self.actions
            .retain(|&id, action| match action.as_mut().poll(cx) {
                Poll::Pending => true,
                Poll::Ready(reply) => {
                    self.ready.push_back((id, reply));
                    false
                }
            });
        if let Some(reply) = self.ready.pop_front() {
            return Poll::Ready(Ok(reply));
        }
        if let Some((&id, &due)) = self.timers.iter().min_by_key(|entry| entry.1) {
            if due <= Instant::now() {
                self.timers.remove(&id);
                return Poll::Ready(Ok((id, Ok(RawValue::NULL.to_owned()))));
            }
            if self.alarm.is_none() {
                let Ok(sender) = alarm() else {
                    return Poll::Ready(Err(Error::Timer));
                };
                self.alarm = Some(sender);
            }
            let sender = self.alarm.as_ref().ok_or(Error::Timer)?;
            match sender.try_send((due, cx.waker().clone())) {
                Ok(()) => (),
                Err(TrySendError::Full(_)) => cx.waker().wake_by_ref(),
                Err(TrySendError::Disconnected(_)) => return Poll::Ready(Err(Error::Timer)),
            }
        }
        Poll::Pending
    }
}

/// One lazy sleeper per run, not one thread per timeout. Drop the sender to interrupt sleep.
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
