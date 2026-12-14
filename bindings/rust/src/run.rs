//! Executor-independent host loop. Poll concurrent tools and deliver one reply at each wait.
use crate::{
    Call, Cell, Error, Event, Failure, Output, Status, Stored, TurnOptions, Value, os::Shared,
};
use std::{
    collections::{BTreeMap, VecDeque},
    future::{Future, poll_fn},
    pin::{Pin, pin},
    sync::mpsc::{RecvTimeoutError, SyncSender, TrySendError, sync_channel},
    task::{Context, Poll, Waker},
    thread,
    time::{Duration, Instant},
};

/// A tool rejection. The guest receives the message verbatim, so omit private host details.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ToolError(String);

impl From<String> for ToolError {
    fn from(message: String) -> Self {
        Self(message)
    }
}

impl From<&str> for ToolError {
    fn from(message: &str) -> Self {
        Self(message.into())
    }
}

impl std::fmt::Display for ToolError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

impl std::error::Error for ToolError {}

/// A tool resolves with JSON or rejects with a message. Cancellation drops the future.
pub type ToolFuture<'a> = Pin<Box<dyn Future<Output = Result<Value, ToolError>> + Send + 'a>>;
/// Each callback receives its call id and JSON input. Keep blocking work off the executor.
pub type Tool<'a> = Box<dyn FnMut(u32, Value) -> ToolFuture<'a> + Send + 'a>;
/// A synchronous callback for one effect.
pub type EventHandler<'a> = Box<dyn FnMut(&Event) + Send + 'a>;

/// Inputs and callbacks for an automatic run.
#[derive(Default)]
pub struct ExecOptions<'a, Input = TurnOptions<'a>> {
    /// Inputs for the session turn.
    /// The automatic driver uses 10,000 fuel per slice when `slice` is zero.
    pub spawn: Input,
    /// An optional allowlist. An empty list denies every tool, including inherited handlers.
    pub allowed_tools: Option<Vec<String>>,
    /// Observe each effect once in emission order.
    pub on_event: Option<EventHandler<'a>>,
    /// Completing this future interrupts a wait or the next slice with `Error::Canceled`.
    pub cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + 'a>>>,
}

impl<'s> From<&'s str> for ExecOptions<'_, TurnOptions<'s>> {
    fn from(source: &'s str) -> Self {
        Self {
            spawn: source.into(),
            ..Self::default()
        }
    }
}

impl<'a> ExecOptions<'a, TurnOptions<'_>> {
    /// Choose the parser for this turn only.
    #[must_use]
    pub const fn language(mut self, language: crate::Language) -> Self {
        self.spawn.language = language;
        self
    }

    /// Observe each effect as the turn runs.
    #[must_use]
    pub fn on_event(mut self, handler: impl FnMut(&Event) + Send + 'a) -> Self {
        self.on_event = Some(Box::new(handler));
        self
    }
}

/// Terminal result across all steps.
#[derive(Debug, PartialEq)]
pub struct ExecResult {
    /// Either `Done` or `Failed`.
    pub status: Status,
    /// Text and images in emission order.
    pub output: Vec<Output>,
    /// Only this turn's writes, with the last value for each key.
    pub stored: Stored,
    /// Guest exception or budget diagnostic.
    pub error: Option<Failure>,
}

impl ExecResult {
    fn fail(mut self, message: &str) -> Self {
        self.status = Status::Failed;
        self.error = Some(Failure::from(message.to_owned()));
        self
    }
}

pub(crate) async fn interrupt(
    mut cancel: Option<Pin<Box<dyn Future<Output = ()> + Send + '_>>>,
    future: impl Future<Output = Result<ExecResult, Error>>,
) -> Result<ExecResult, Error> {
    let mut run = pin!(future);
    poll_fn(|cx| {
        if let Some(signal) = &mut cancel {
            if signal.as_mut().poll(cx).is_ready() {
                return Poll::Ready(Err(Error::Canceled));
            }
        }
        run.as_mut().poll(cx)
    })
    .await
}

impl Shared {
    pub(crate) async fn drive<Input>(
        &self,
        cell: &mut Cell,
        mut options: ExecOptions<'_, Input>,
        mut machine: Option<&mut crate::os::Run<'_>>,
        mut listeners: Option<&mut crate::listeners::Listeners>,
    ) -> Result<ExecResult, Error> {
        let mut result = ExecResult {
            status: Status::Done,
            output: vec![],
            stored: Stored::new(),
            error: None,
        };
        let mut work = Work::default();
        let mut room: u64 = 16 << 20;
        loop {
            if let Some(run) = machine.as_deref_mut() {
                if !run.admit(&cell.state.events) {
                    return Ok(result);
                }
            }
            for event in cell.state.events.drain(..) {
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
                        let Some(left) = room.checked_sub(size.max(1) as u64) else {
                            if let Some(run) = machine {
                                run.stop = Some(crate::os::Outcome::Limited(
                                    crate::os::Limit::OutputBytes,
                                ));
                            }
                            return Ok(result.fail("Output exceeds 16 MiB."));
                        };
                        room = left;
                        result.output.push(item);
                    }
                    Event::Store { key, value } => {
                        result.stored.insert(key, value);
                    }
                    _ => (),
                }
            }
            let status = cell.state.status;
            if matches!(status, Status::Done | Status::Failed) {
                return Ok(ExecResult {
                    status,
                    error: cell.state.error.take(),
                    ..result
                });
            }
            // Return control between steps even when every tool resolves immediately.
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
                if let Some(run) = machine {
                    run.stop = Some(crate::os::Outcome::Limited(crate::os::Limit::Operations));
                }
                return Ok(result.fail("More than 256 pending calls."));
            }
            // Bare Wasm has no timer thread. The caller can settle timers through Cell.
            #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
            if cell
                .state
                .pending
                .iter()
                .any(|call| matches!(call, Call::Timer { .. }))
            {
                return Err(Error::Timer);
            }
            work.dispatch(
                &cell.state.pending,
                self,
                options.allowed_tools.as_deref(),
                machine.as_deref(),
            );
            let (id, reply) = poll_fn(|cx| work.poll(cx)).await?;
            match reply {
                Ok(value) => cell.resolve(id, value)?,
                Err(reason) => cell.reject(id, reason.0)?,
            };
        }
    }
}

type Reply = (u32, Result<Value, ToolError>);

#[derive(Default)]
struct Work<'a> {
    fetch_used: bool,
    tools: BTreeMap<u32, ToolFuture<'a>>,
    ready: VecDeque<Reply>,
    timers: BTreeMap<u32, Instant>,
    alarm: Option<SyncSender<(Instant, Waker)>>,
}

impl<'a> Work<'a> {
    fn dispatch(
        &mut self,
        pending: &[Call],
        shared: &Shared,
        allowed: Option<&[String]>,
        machine: Option<&crate::os::Run<'_>>,
    ) {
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
                    self.tools.entry(*id).or_insert_with(|| {
                        let missing = || -> ToolFuture<'a> {
                            Box::pin(std::future::ready(Err(
                                format!("Unknown tool: {name}").into()
                            )))
                        };
                        if allowed.is_some_and(|names| !names.contains(name)) {
                            return missing();
                        }
                        if name == "fetch" {
                            if let Some((net, run, deadline)) =
                                machine.and_then(|m| m.fetch.as_ref())
                            {
                                // Reserve before polling so concurrent calls share one attempt.
                                if std::mem::replace(&mut self.fetch_used, true) {
                                    return Box::pin(std::future::ready(Err("limit".into())));
                                }
                                let Ok(key) = serde_json::to_string(&(run, id)) else {
                                    return missing();
                                };
                                return net.guest(key, input, *deadline);
                            }
                        }
                        // Hold the lock only to construct the future, never while polling it.
                        let Some(mut tool) = shared.tools.get(name).and_then(|t| t.lock().ok())
                        else {
                            return missing();
                        };
                        tool(*id, input.clone())
                    });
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
        self.tools.retain(|&id, tool| match tool.as_mut().poll(cx) {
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
                return Poll::Ready(Ok((id, Ok(Value::Null))));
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
pub(crate) fn alarm() -> std::io::Result<SyncSender<(Instant, Waker)>> {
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
