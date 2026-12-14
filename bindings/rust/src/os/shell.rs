//! Inspect and run shell scripts on the owner's private machine.
use super::{Grants, HostError, Scoped, Shared, files};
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
    programs: Option<&'a [String]>,
    fuel: u64,
    memory: u32,
}

/// The shell shares the private volume and closes with its owner.
pub struct Shell {
    shared: Arc<Shared>,
    access: Option<Arc<files::Access>>,
    grants: Grants,
}

impl Shell {
    pub(super) fn new(view: &Scoped, fs: &files::Files) -> Self {
        Self {
            shared: Arc::clone(&view.shared),
            access: if fs.enabled { fs.access.clone() } else { None },
            grants: view.grants.clone(),
        }
    }

    /// Inspect the entire script without opening files or executing commands.
    /// # Errors
    /// Rejects closed or disabled shells, malformed input and exhausted limits.
    pub fn inspect<'a>(&self, options: impl Into<Source<'a>>) -> Result<Inspection, HostError> {
        self.call(options.into().source, false)
    }

    /// Execute on the private machine without host commands or callbacks.
    /// # Errors
    /// Also rejects unsupported scripts and denied operations.
    pub fn exec<'a>(&self, options: impl Into<Source<'a>>) -> Result<Output, HostError> {
        self.call(options.into().source, true)
    }

    fn call<T: DeserializeOwned>(&self, source: &str, execute: bool) -> Result<T, HostError> {
        let mut active = self.shared.lock();
        if active.closed {
            return Err(HostError::Closed);
        }
        if !self.grants.allows("sh") {
            return Err(HostError::Denied);
        }
        // Apply the shell parser's byte bound before JSON escaping allocates a buffer.
        if source.len() > 64 << 10 {
            return Err(HostError::Limit);
        }
        let volume = active.volume.as_mut().ok_or(HostError::Denied)?;
        let access = self.access.as_deref();
        let request = serde_json::to_vec(&Request {
            source,
            execute,
            cwd: access.map_or("/work", |a| &a.cwd),
            read: access.map_or("", |a| &a.read),
            write: access.map_or("", |a| &a.write),
            files: access.is_some(),
            programs: self.grants.shell_programs.as_deref(),
            fuel: self.grants.fuel,
            memory: self.grants.memory,
        })
        .map_err(|_encoding| HostError::InvalidText)?;
        serde_json::from_slice(volume.shell(&request)?)
            .map_err(|_json| HostError::Driver(crate::Error::InvalidReport))
    }
}
