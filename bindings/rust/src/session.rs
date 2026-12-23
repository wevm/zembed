//! Keep one realm across turns. A manual turn borrows the session exclusively.
use crate::{
    Cell, Error, Event, ExecOptions, Limits, Run, RunError, State, Stored, Value, native,
    run::{self, Stop},
    sandbox::{self, HostError, JavaScript},
};
use std::{marker::PhantomData, sync::Arc};

/// Initial realm contents and fixed ceilings for all turns.
#[derive(Debug, Clone)]
pub struct SessionOptions<'a> {
    /// Heap size and per-turn budget ceilings under the runtime limits.
    pub limits: Limits,
    /// Initial entries for `load`.
    pub stored: Stored,
    /// Metadata for `ALL_TOOLS`.
    pub all_tools: Option<&'a serde_json::value::RawValue>,
    /// Immutable JSON for every turn, read as `context` from `zembed:cell`.
    pub context: Option<Value>,
    /// Single-use binary inputs for the realm, as for `SpawnOptions::bytes`.
    pub bytes: crate::Bytes,
    /// Room for writes across all turns. `None` inherits the tool's room, or the core's 1 MiB
    /// without one.
    pub storage_bytes: Option<u32>,
}

impl Default for SessionOptions<'_> {
    fn default() -> Self {
        Self {
            limits: Limits::default(),
            stored: Stored::new(),
            all_tools: None,
            context: None,
            bytes: crate::Bytes::new(),
            storage_bytes: None,
        }
    }
}

impl SessionOptions<'_> {
    /// Seed the realm with entries for `load`.
    #[must_use]
    pub fn stored(mut self, stored: Stored) -> Self {
        self.stored = stored;
        self
    }

    /// Add a single-use binary input that the realm takes once from `zembed:cell`.
    #[must_use]
    pub fn bytes(mut self, name: impl Into<String>, data: impl Into<Vec<u8>>) -> Self {
        self.bytes.insert(name.into(), data.into());
        self
    }

    /// Attach immutable JSON that every turn reads from `zembed:cell`.
    #[must_use]
    pub fn context(mut self, context: Value) -> Self {
        self.context = Some(context);
        self
    }
}

/// Only fuel and slice size can change between turns. Zero inherits a nonzero ceiling.
#[derive(Debug, Default, Clone, Copy)]
pub struct TurnLimits {
    /// Total fuel for the module.
    pub max_checks: u64,
    /// Fuel per slice.
    pub slice: u64,
}

/// A new module in an existing realm.
#[derive(Debug, Default, Clone, Copy)]
pub struct TurnOptions {
    /// Erase TypeScript types before the turn. `None` follows the sandbox's setting.
    pub typescript: Option<bool>,
    /// Optional reductions to the session's per-turn budgets.
    pub limits: TurnLimits,
}

/// Session operations under the owner's grants.
pub struct Sessions<'r>(&'r JavaScript);

impl JavaScript {
    /// Start an empty session with the tool's limits and grants.
    ///
    /// # Errors
    /// Returns an error if allocation or realm initialization fails.
    pub fn new_session(&self) -> Result<Session<'_>, Error> {
        self.session().create(SessionOptions::default())
    }

    /// Create or restore persistent realms on this machine.
    pub fn session(&self) -> Sessions<'_> {
        Sessions(self)
    }
}

impl<'r> Sessions<'r> {
    /// Allocate a fresh realm without running a module.
    ///
    /// # Errors
    /// Returns an error if allocation or realm initialization fails.
    pub fn create(&self, options: SessionOptions<'_>) -> Result<Session<'r>, Error> {
        let mut json = crate::json!({
            "bytes": sandbox::handles(&options.bytes),
            "limits": sandbox::cell_limits(options.limits),
            "stored": options.stored,
        });
        if let Some(bytes) = options.storage_bytes {
            crate::set(&mut json, "storageBytes", bytes);
        }
        if let Some(tools) = options.all_tools {
            crate::set(
                &mut json,
                "allTools",
                serde_json::from_str::<Value>(tools.get()).unwrap_or_default(),
            );
        }
        if let Some(context) = options.context {
            crate::set(&mut json, "context", context);
        }
        let raw = self.0.view.handle.session(&json.to_string())?;
        Ok(Session::new(self.0, raw))
    }

    /// Restore an idle or active realm. Claim any unfinished turn with [`Session::current`].
    /// Snapshots omit host policy. This tool's grants apply to the restored realm.
    ///
    /// # Errors
    /// Returns an error if the snapshot, heap size or pending calls fail validation.
    pub fn restore(&self, snapshot: &[u8]) -> Result<Session<'r>, Error> {
        self.restore_with_limits(snapshot, Limits::default())
    }

    /// Restore with a heap size and tighter budgets within the tool's ceilings.
    ///
    /// # Errors
    /// Returns an error for invalid snapshots or insufficient memory.
    pub fn restore_with_limits(
        &self,
        snapshot: &[u8],
        limits: Limits,
    ) -> Result<Session<'r>, Error> {
        let options = crate::json!({ "limits": sandbox::cell_limits(limits) }).to_string();
        let raw = self.0.view.handle.restore_session(snapshot, &options)?;
        Ok(Session::new(self.0, raw))
    }
}

/// One realm. After a hard failure or abandonment, restore an earlier snapshot explicitly.
pub struct Session<'r> {
    runtime: &'r JavaScript,
    raw: native::Session,
    listeners: crate::listeners::Listeners,
}

fn turn_json(options: TurnOptions, tools: Option<&Vec<String>>) -> String {
    let mut limits = serde_json::Map::new();
    if options.limits.max_checks != 0 {
        limits.insert("maxChecks".into(), options.limits.max_checks.into());
    }
    if options.limits.slice != 0 {
        limits.insert("slice".into(), options.limits.slice.into());
    }
    let mut json = crate::json!({ "limits": limits });
    if let Some(typescript) = options.typescript {
        crate::set(&mut json, "typescript", typescript);
    }
    if let Some(tools) = tools {
        crate::set(&mut json, "tools", crate::json!(tools));
    }
    json.to_string()
}

impl<'r> Session<'r> {
    fn new(runtime: &'r JavaScript, raw: native::Session) -> Self {
        Self {
            runtime,
            raw,
            listeners: crate::listeners::Listeners::default(),
        }
    }

    /// Observe exec events in registration order before the turn hook and tools.
    /// Drop the guard to detach. Snapshots omit listeners and the session owns their captures.
    pub fn on(
        &mut self,
        kind: crate::EventKind,
        listener: impl FnMut(&Event) + Send + 'static,
    ) -> crate::Subscription {
        self.listeners.add(kind, Box::new(listener))
    }

    /// Drive one turn with the runtime's tools. `stored` contains only this turn's writes.
    ///
    /// # Errors
    /// Returns the guest stops of a fresh run, [`RunError::Cancelled`] on cancellation, and
    /// [`RunError::Host`] on an unavailable session, report or timer failure.
    pub async fn exec(&mut self, source: &str) -> Result<Run, RunError> {
        self.exec_with(source, ExecOptions::default()).await
    }

    /// Drive one turn with explicit settings and callbacks.
    ///
    /// # Errors
    /// Returns the errors of [`Self::exec`].
    pub async fn exec_with(
        &mut self,
        source: &str,
        options: ExecOptions<'_>,
    ) -> Result<Run, RunError> {
        let json = turn_json(options.spawn, options.tools.as_ref());
        let job = self.raw.exec(source, &json)?;
        let mut on_event = options.on_event;
        let listeners = &mut self.listeners;
        let stop = run::drive(
            &job,
            &self.runtime.view.shared,
            |event| {
                listeners.emit(&event);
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

    /// Borrow the session until the manual turn ends. Drop a finished turn before the next.
    ///
    /// # Errors
    /// Returns an error on an unavailable session or invalid report.
    pub fn spawn(&mut self, source: &str) -> Result<Turn<'_>, Error> {
        self.spawn_with(source, TurnOptions::default())
    }

    /// Start a manual turn with explicit settings.
    ///
    /// # Errors
    /// Returns an error on an unavailable session or invalid report.
    pub fn spawn_with(&mut self, source: &str, options: TurnOptions) -> Result<Turn<'_>, Error> {
        let job = self.raw.spawn(source, &turn_json(options, None))?;
        self.turn(job)
    }

    fn turn(&mut self, job: native::Job) -> Result<Turn<'_>, Error> {
        Ok(Turn {
            cell: Cell::new(job, Arc::clone(&self.runtime.view.shared))?,
            session: PhantomData,
        })
    }

    /// Claim an active turn once after restore. Its pending calls emit no new events.
    pub fn current(&mut self) -> Option<Turn<'_>> {
        let job = self.raw.current()?;
        self.turn(job).ok()
    }

    /// Copy a portable snapshot between turns or before claiming a restored turn.
    ///
    /// # Errors
    /// Returns an error if the session cannot resume or exceeds the snapshot limit.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, Error> {
        self.raw.snapshot()
    }
}

/// Exclusive access to one turn. Dropping a paused or waiting turn closes the session, whose
/// later calls return [`Error::Closed`].
pub struct Turn<'s> {
    cell: Cell,
    session: PhantomData<&'s mut ()>,
}

impl Turn<'_> {
    /// Borrow the last stop.
    pub const fn state(&self) -> &State {
        self.cell.state()
    }

    /// Run the session's tools and timers until only the host's calls remain, as
    /// [`Cell::next`].
    ///
    /// # Errors
    /// Returns an error on close, an unanswered pass or an invalid report.
    pub async fn next(&mut self) -> Result<Option<&State>, Error> {
        self.cell.next().await
    }

    /// Take the turn's outcome once [`Turn::next`] returns `None`, as [`Cell::result`].
    pub fn result(&mut self) -> Option<Result<crate::Run, crate::RunError>> {
        self.cell.result()
    }

    /// Move the current effects to the host without losing pending calls.
    pub fn drain_events(&mut self) -> std::vec::Drain<'_, Event> {
        self.cell.drain_events()
    }

    /// Fulfill a tool promise or fire a timer.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn resolve(&mut self, id: u32, value: impl Into<Value>) -> Result<&State, Error> {
        self.cell.resolve(id, value)
    }

    /// Reject a tool promise.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn reject(&mut self, id: u32, value: impl Into<Value>) -> Result<&State, Error> {
        self.cell.reject(id, value)
    }

    /// Settle a call with validated JSON.
    ///
    /// # Errors
    /// Returns an error for an unknown call or invalid report.
    pub fn settle_json(
        &mut self,
        id: u32,
        value: &serde_json::value::RawValue,
        failed: bool,
    ) -> Result<&State, Error> {
        self.cell.settle_json(id, value, failed)
    }

    /// Resume a paused turn for one slice.
    ///
    /// # Errors
    /// Returns an error outside a pause or on an invalid report.
    pub fn proceed(&mut self) -> Result<&State, Error> {
        self.cell.proceed()
    }

    /// Copy a paused or waiting turn and its realm.
    ///
    /// # Errors
    /// Returns an error after termination or if the snapshot exceeds 8 MiB.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, Error> {
        self.cell.snapshot()
    }
}
