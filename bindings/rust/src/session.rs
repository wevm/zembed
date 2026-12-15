//! Keep one realm across turns. A manual turn borrows the session exclusively.
use crate::{
    Cell, Error, Event, ExecOptions, Limits, Run, RunError, State, Status, Stored, Value, budget,
    run, sandbox::JavaScript,
};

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
    /// Room for writes across all turns.
    pub storage_bytes: u32,
}

impl Default for SessionOptions<'_> {
    fn default() -> Self {
        Self {
            limits: Limits::default(),
            stored: Stored::new(),
            all_tools: None,
            context: None,
            bytes: crate::Bytes::new(),
            storage_bytes: 1 << 20,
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
        let limits = options
            .limits
            .restricted(self.0.limits)
            .ok_or(Error::Open)?;
        let (mut handle, context) = self.0.allocate(options, None, true)?;
        handle.init_session(&context)?;
        Ok(Session {
            #[cfg(feature = "web")]
            host: handle.host(),
            runtime: self.0,
            limits,
            cell: Cell::new(handle, Some(self.0.shared.clone())),
            listeners: crate::listeners::Listeners::default(),
            phase: Phase::Idle,
        })
    }

    /// Restore an idle or active realm. Claim any unfinished turn with [`Session::current`].
    /// Snapshots omit host policy. This tool's grants apply to the restored realm.
    ///
    /// # Errors
    /// Returns an error if the snapshot, heap size or pending calls fail validation.
    pub fn restore(&self, snapshot: &[u8]) -> Result<Session<'r>, Error> {
        self.restore_with_limits(snapshot, Limits::default())
    }

    /// Restore under limits from the host journal, within the runtime ceilings.
    ///
    /// # Errors
    /// Returns an error for invalid snapshots, reports or insufficient memory.
    pub fn restore_with_limits(
        &self,
        snapshot: &[u8],
        limits: Limits,
    ) -> Result<Session<'r>, Error> {
        let cell = self.0.thaw(snapshot, limits, true)?;
        let phase = match cell.state.status {
            Status::Ok => Phase::Idle,
            Status::Waiting | Status::Paused => Phase::Restored,
            Status::Failed | Status::Limited(_) => return Err(Error::Restore),
        };
        Ok(Session {
            runtime: self.0,
            limits: limits.restricted(self.0.limits).ok_or(Error::Open)?,
            #[cfg(feature = "web")]
            host: cell.handle.host(),
            cell,
            listeners: crate::listeners::Listeners::default(),
            phase,
        })
    }
}

enum Phase {
    Idle,
    Restored,
    Unavailable,
}

/// One realm. After a hard failure or abandonment, restore an earlier snapshot explicitly.
pub struct Session<'r> {
    #[cfg(feature = "web")]
    host: std::sync::Arc<crate::providers::Adapter>,
    runtime: &'r JavaScript,
    limits: Limits,
    cell: Cell,
    listeners: crate::listeners::Listeners,
    phase: Phase,
}

impl Session<'_> {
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
        mut options: ExecOptions<'_>,
    ) -> Result<Run, RunError> {
        run::interrupt(options.cancel.take(), async {
            if options.spawn.limits.slice == 0 && self.limits.slice == 0 {
                options.spawn.limits.slice = 10_000;
            }
            let limits = self.turn_limits(options.spawn);
            let names = options
                .tools
                .as_ref()
                .map(|tools| crate::json!(tools).to_string());
            let mut driver = self.runtime.session_driver(
                options.tools.take(),
                limits,
                #[cfg(feature = "node")]
                self.host.clone(),
            )?;
            self.begin(
                source,
                options.spawn,
                driver.files_enabled(),
                names.as_deref().unwrap_or_default(),
            )?;
            let shared = &self.runtime.shared;
            let result = shared
                .drive_session(driver.drive(&mut self.cell, options, Some(&mut self.listeners)))
                .await;
            // A driver stop or a host failure leaves the turn open in the engine.
            if driver.stop.is_none()
                && !matches!(result, Err(RunError::Host(_) | RunError::Cancelled { .. }))
                && self.cell.handle.idle()
            {
                self.phase = Phase::Idle;
            }
            result
        })
        .await
    }

    fn turn_limits(&self, options: TurnOptions) -> Limits {
        Limits {
            max_checks: budget(options.limits.max_checks, self.limits.max_checks),
            slice: budget(options.limits.slice, self.limits.slice),
            ..self.limits
        }
    }

    fn begin(
        &mut self,
        source: &str,
        options: TurnOptions,
        files: bool,
        names: &str,
    ) -> Result<(), Error> {
        self.runtime.check()?;
        if !matches!(self.phase, Phase::Idle) {
            return Err(Error::SessionUnavailable);
        }
        let limits = self.turn_limits(options);
        // Only a terminal engine stop can release the session, even if a future never returns.
        self.phase = Phase::Unavailable;
        self.cell.recover_pending = false;
        #[cfg(not(feature = "node"))]
        let _ = files;
        #[cfg(feature = "web")]
        {
            let mut adapter = self.host.clone();
            #[cfg(feature = "node")]
            if adapter.private && !files {
                // The realm caches its connection status across turns, not its grants.
                let host = &mut std::sync::Arc::make_mut(&mut adapter).host;
                host.read.clear();
                host.write.clear();
            }
            // A turn that names its tools keeps only those synchronous tools.
            if let Ok(kept) = serde_json::from_str::<Vec<String>>(names) {
                let tools = &mut std::sync::Arc::make_mut(&mut adapter).tools;
                std::sync::Arc::make_mut(tools).retain(|name, _| kept.contains(name));
            }
            self.cell.handle.set_host(adapter);
        }
        let status = self.cell.handle.turn(
            source,
            self.runtime.shared.language(options.typescript),
            limits,
            names,
        )?;
        self.cell.update(status)?;
        Ok(())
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
        self.begin(source, options, true, "")?;
        self.cell.supplied = self.runtime.supplied(crate::Timers::Auto);
        Ok(Turn {
            cell: &mut self.cell,
            phase: &mut self.phase,
        })
    }

    /// Claim an active turn once after restore. Its pending calls emit no new events.
    pub fn current(&mut self) -> Option<Turn<'_>> {
        if !matches!(self.phase, Phase::Restored) {
            return None;
        }
        self.phase = Phase::Unavailable;
        Some(Turn {
            cell: &mut self.cell,
            phase: &mut self.phase,
        })
    }

    /// Copy a portable snapshot between turns or before claiming a restored turn.
    ///
    /// # Errors
    /// Returns an error if the session cannot resume or exceeds the snapshot limit.
    pub fn snapshot(&mut self) -> Result<Vec<u8>, Error> {
        self.runtime.check()?;
        if matches!(self.phase, Phase::Unavailable) {
            return Err(Error::SessionUnavailable);
        }
        self.cell.handle.snapshot()
    }
}

/// Exclusive access to one turn. Dropping a paused or waiting turn abandons the session.
/// Never expose a mutable `Cell` reference: a caller could swap it into the recycle pool.
pub struct Turn<'s> {
    cell: &'s mut Cell,
    phase: &'s mut Phase,
}

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        let state = self.cell.state();
        if (matches!(state.status, Status::Ok | Status::Limited(_))
            || (state.status == Status::Failed && state.error.is_some()))
            && self.cell.handle.idle()
        {
            *self.phase = Phase::Idle;
        }
    }
}

impl Turn<'_> {
    /// Borrow the last stop.
    pub fn state(&self) -> &State {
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
