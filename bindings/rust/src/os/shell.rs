//! Inspect and run shell scripts with private files and an optional live workspace.
mod checkpoint;

use super::{Grants, HostError, Scoped, Shared, View, files, mount, python};
pub use checkpoint::AdvanceError;
use serde::{Deserialize, de::DeserializeOwned};
use std::sync::Arc;

/// Input to either shell operation. A string slice also converts to this type.
pub struct Source<'a> {
    /// Complete shell script.
    pub source: &'a str,
}

impl<'a> From<&'a str> for Source<'a> {
    fn from(source: &'a str) -> Self {
        Self { source }
    }
}

/// One obstacle to static support.
#[derive(Debug, Deserialize, PartialEq, Eq)]
pub struct Reason {
    /// Diagnostic identifier.
    pub code: String,
    /// Byte position in the UTF-8 source.
    pub offset: u32,
}

/// Command discovery under the current grants. Inspection grants no authority.
#[derive(Debug, Deserialize, PartialEq, Eq)]
pub struct Inspection {
    /// Literal names in parser order, including repeats.
    pub commands: Vec<String>,
    /// Distinct unregistered names in first-use order.
    pub missing: Vec<String>,
    /// Obstacles to execution.
    pub reasons: Vec<Reason>,
    /// True for a complete walk with no obstacles.
    pub supported: bool,
}

/// Guest status and owned output streams.
#[derive(Debug, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Output {
    /// Standard output bytes.
    pub stdout: Vec<u8>,
    /// Standard error bytes.
    pub stderr: Vec<u8>,
    /// Guest exit status.
    pub exit_code: u8,
}

fn span(frame: &mut Vec<u8>, value: &str) -> Result<(), HostError> {
    let len = u32::try_from(value.len()).map_err(|_| HostError::Limit)?;
    frame.extend_from_slice(&len.to_le_bytes());
    frame.extend_from_slice(value.as_bytes());
    Ok(())
}

#[derive(Deserialize)]
struct Wait<'a> {
    token: u32,
    op: &'a str,
}

#[derive(Deserialize)]
struct PythonCall {
    argv: Vec<String>,
    fuel: u64,
}

#[derive(Deserialize)]
struct Effect {
    token: u32,
    op: mount::Op,
    path: String,
    bytes: Vec<u8>,
}

impl Effect {
    fn dispatch(
        self,
        session: &mount::Session<'_>,
        sequence: &mut u32,
    ) -> Result<Vec<u8>, mount::Error> {
        let mut next_id = || {
            *sequence = sequence.checked_add(1).ok_or(mount::Error::Limit)?;
            Ok::<_, mount::Error>(format!("sh:{}:{sequence}", session.epoch))
        };
        let (op, expected_revision) = if self.op == mount::Op::Replace {
            match session.execute(&mount::Request {
                id: next_id()?,
                op: mount::Op::Read,
                path: self.path.clone(),
                bytes: vec![],
                expected_revision: None,
            }) {
                Ok(current) => (self.op, Some(current.revision)),
                Err(mount::Error::NotFound) => (mount::Op::Create, None),
                Err(error) => return Err(error),
            }
        } else {
            (self.op, None)
        };
        let request = mount::Request {
            id: next_id()?,
            op,
            path: self.path,
            bytes: self.bytes,
            expected_revision,
        };
        let reply = session.execute(&request)?;
        if (self.op == mount::Op::Replace && reply.bytes != request.bytes)
            || (self.op == mount::Op::Append && !reply.bytes.ends_with(&request.bytes))
        {
            return Err(mount::Error::Invalid);
        }
        let mut frame = vec![0];
        frame.extend_from_slice(&self.token.to_le_bytes());
        if self.op == mount::Op::Read {
            frame.extend_from_slice(&reply.bytes);
        }
        Ok(frame)
    }
}

// Release the suspended script on worker failure, including unwinding through a callback.
struct Pending<'a> {
    shared: &'a Shared,
    token: Option<u32>,
}

impl Drop for Pending<'_> {
    fn drop(&mut self) {
        if let Some(token) = self.token {
            let [a, b, c, d] = token.to_le_bytes();
            if let Some(volume) = self.shared.lock().volume.as_mut() {
                let _ = volume.shell(&[1, a, b, c, d]);
            }
        }
    }
}

/// The shell shares the private volume and closes with its owner.
pub struct Shell {
    shared: Arc<Shared>,
    access: Option<Arc<files::Access>>,
    mount: Option<Arc<mount::Mount>>,
    grants: Grants,
}

impl Shell {
    pub(super) fn new(view: &Scoped, fs: &files::Files, mount: Option<Arc<mount::Mount>>) -> Self {
        Self {
            shared: Arc::clone(&view.shared),
            access: if fs.enabled { fs.access.clone() } else { None },
            mount: mount.filter(|m| fs.enabled && m.grants.read),
            grants: view.grants.clone(),
        }
    }

    /// Inspect the entire script without opening files or executing commands.
    /// # Errors
    /// Rejects closed or disabled shells, malformed input and exhausted limits.
    pub fn inspect<'a>(&self, options: impl Into<Source<'a>>) -> Result<Inspection, HostError> {
        self.call(options.into().source, false)
    }

    /// Execute without host commands. With `py`, standalone `python` and `python3` commands
    /// run under this view's grants. The first live file request claims `/w` for this script.
    /// Each claim fences earlier sessions. The shell never retries a failed effect.
    /// # Errors
    /// Also rejects unsupported scripts and denied operations. Worker failures return
    /// [`HostError::Mount`] without rolling back earlier writes.
    pub fn exec<'a>(&self, options: impl Into<Source<'a>>) -> Result<Output, HostError> {
        self.call(options.into().source, true)
    }

    fn call<T: DeserializeOwned>(&self, source: &str, execute: bool) -> Result<T, HostError> {
        if self.shared.lock().closed {
            return Err(HostError::Closed);
        }
        if !self.grants.allows("sh") {
            return Err(HostError::Denied);
        }
        if source.len() > 64 << 10 {
            return Err(HostError::Limit);
        }
        let access = self.access.as_deref();
        let fields = [
            source,
            access.map_or("/work", |a| &a.cwd),
            access.map_or("", |a| &a.read),
            access.map_or("", |a| &a.write),
        ];
        let programs = self.grants.shell_programs.as_deref().unwrap_or_default();
        let count = u32::try_from(programs.len()).map_err(|_| HostError::Limit)?;
        // Reserve the fixed header, program count and each length-prefixed UTF-8 span.
        let mut size = 17 + 4;
        for value in fields
            .into_iter()
            .chain(programs.iter().map(String::as_str))
        {
            size += 4 + value.len();
            if size > 512 << 10 {
                return Err(HostError::Limit);
            }
        }
        let rights = self
            .mount
            .as_ref()
            .map_or(0, |m| 1 | (u8::from(m.grants.write) << 1));
        let python = if self.grants.allows("py") {
            2
        } else {
            u8::from(self.shared.python_installed)
        };
        let mut request = Vec::with_capacity(size);
        request.extend_from_slice(&[
            2,
            u8::from(execute),
            u8::from(access.is_some()),
            rights,
            python,
        ]);
        request.extend_from_slice(&self.grants.memory.to_le_bytes());
        request.extend_from_slice(&self.grants.fuel.to_le_bytes());
        debug_assert_eq!(request.len(), 17);
        for field in fields {
            span(&mut request, field)?;
        }
        request.extend_from_slice(&count.to_le_bytes());
        for program in programs {
            span(&mut request, program)?;
        }
        debug_assert_eq!(request.len(), size);
        self.drive(request, execute)
    }

    fn drive<T: DeserializeOwned>(
        &self,
        mut request: Vec<u8>,
        execute: bool,
    ) -> Result<T, HostError> {
        let mut session = None;
        let mut sequence = 0;
        let mut pending = Pending {
            shared: &self.shared,
            token: None,
        };
        loop {
            let mut active = self.shared.lock();
            if active.closed {
                return Err(HostError::Closed);
            }
            let volume = active.volume.as_mut().ok_or(HostError::Denied)?;
            let reply = volume.shell(&request)?;
            pending.token = None;
            if let Ok(result) = serde_json::from_slice(reply) {
                return Ok(result);
            }
            let invalid = |_| HostError::Driver(crate::Error::InvalidReport);
            let wait: Wait<'_> = serde_json::from_slice(reply).map_err(invalid)?;
            pending.token = Some(wait.token);
            if !execute {
                return Err(HostError::Driver(crate::Error::InvalidReport));
            }
            if wait.op == "python" {
                let token = wait.token;
                let call = serde_json::from_slice(reply).map_err(invalid)?;
                // Python can suspend on the same private volume. Never hold its lock here.
                drop(active);
                request = self.python(token, &call)?;
                continue;
            }
            let effect: Effect = serde_json::from_slice(reply).map_err(invalid)?;
            drop(active);
            let claim = match &session {
                Some(claim) => claim,
                None => session.insert(
                    mount::Session::claim(self.mount.as_deref(), &self.shared)
                        .map_err(HostError::Mount)?,
                ),
            };
            request = effect
                .dispatch(claim, &mut sequence)
                .map_err(HostError::Mount)?;
        }
    }

    fn python(&self, token: u32, call: &PythonCall) -> Result<Vec<u8>, HostError> {
        // Bind only the shell's private roots, never a live mount or a sibling's grants.
        let mut fs = files::Files::disabled(Arc::clone(&self.shared));
        fs.access.clone_from(&self.access);
        fs.enabled = self.access.is_some();
        let view = View::new(fs, self.grants.clone(), None);
        let argv: Vec<_> = call.argv.iter().map(String::as_str).collect();
        let output = view.py().command(python::Command {
            argv: &argv,
            fuel: Some(call.fuel),
            ..Default::default()
        })?;
        let len = u32::try_from(output.stdout.len()).map_err(|_| HostError::Limit)?;
        let mut frame = Vec::with_capacity(10 + output.stdout.len() + output.stderr.len());
        frame.push(0);
        frame.extend_from_slice(&token.to_le_bytes());
        frame.push(output.code);
        frame.extend_from_slice(&len.to_le_bytes());
        frame.extend_from_slice(output.stdout.as_bytes());
        frame.extend_from_slice(output.stderr.as_bytes());
        Ok(frame)
    }
}
