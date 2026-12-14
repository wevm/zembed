//! Inspect and run shell scripts with private files and an optional live workspace.
use super::{Grants, HostError, Scoped, Shared, files, mount};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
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

#[derive(Serialize)]
struct Request<'a> {
    source: &'a str,
    execute: bool,
    cwd: &'a str,
    read: &'a str,
    write: &'a str,
    files: bool,
    rights: u8,
    programs: Option<&'a [String]>,
    fuel: u64,
    memory: u32,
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
        let expected_revision = if self.op == mount::Op::Replace {
            let current = session.execute(&mount::Request {
                id: next_id()?,
                op: mount::Op::Read,
                path: self.path.clone(),
                bytes: vec![],
                expected_revision: None,
            })?;
            Some(current.revision)
        } else {
            None
        };
        let request = mount::Request {
            id: next_id()?,
            op: self.op,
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

    /// Execute without host commands. The first live file request claims `/w` for this script.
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
        // Apply the shell parser's byte bound before JSON escaping allocates a buffer.
        if source.len() > 64 << 10 {
            return Err(HostError::Limit);
        }
        let access = self.access.as_deref();
        let mut request = serde_json::to_vec(&Request {
            source,
            execute,
            cwd: access.map_or("/work", |a| &a.cwd),
            read: access.map_or("", |a| &a.read),
            write: access.map_or("", |a| &a.write),
            files: access.is_some(),
            rights: self
                .mount
                .as_ref()
                .map_or(0, |m| 1 | (u8::from(m.grants.write) << 1)),
            programs: self.grants.shell_programs.as_deref(),
            fuel: self.grants.fuel,
            memory: self.grants.memory,
        })
        .map_err(|_encoding| HostError::InvalidText)?;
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
            let effect: Effect = serde_json::from_slice(reply)
                .map_err(|_| HostError::Driver(crate::Error::InvalidReport))?;
            pending.token = Some(effect.token);
            drop(active);
            if !execute {
                return Err(HostError::Driver(crate::Error::InvalidReport));
            }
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
}
