//! Run embedded Python against the current view's private files.
use super::{HostError, View, files, native};
use serde::{Deserialize, Serialize};

/// Python source and inputs for one fresh invocation.
#[derive(Default)]
pub struct Exec<'a> {
    /// Source for `python3 -c`.
    pub source: &'a str,
    /// Standard input text.
    pub stdin: &'a str,
    /// Arguments after the source, without shell expansion.
    pub args: &'a [&'a str],
    /// Select optional embedded packages. Defaults to none.
    pub packages: &'a [&'a str],
    /// Positive budget. Defaults to ten million units or the lower view ceiling.
    pub fuel: Option<u64>,
}

impl<'a> From<&'a str> for Exec<'a> {
    fn from(source: &'a str) -> Self {
        Self {
            source,
            ..Self::default()
        }
    }
}

/// Inputs for one command without shell expansion.
#[derive(Clone, Copy, Default, Serialize)]
pub struct Command<'a> {
    /// Full argument vector including `python` or `python3`.
    pub argv: &'a [&'a str],
    /// Standard input text.
    pub stdin: &'a str,
    /// Positive budget. Defaults to ten million units or the lower view ceiling.
    pub fuel: Option<u64>,
    /// Select optional embedded packages. Defaults to none.
    pub packages: &'a [&'a str],
}

/// Captured text and exit code, including guest errors.
#[derive(Debug, Deserialize, PartialEq, Eq)]
pub struct Output {
    /// Standard output.
    pub stdout: String,
    /// Standard error.
    pub stderr: String,
    /// Guest exit code.
    pub code: u8,
}

/// A synchronous interpreter bound to one view.
pub struct Python<'a>(pub(super) &'a View);

impl Python<'_> {
    /// Execute source as `python3 -c`.
    ///
    /// # Errors
    /// Returns the same admission and bridge errors as [`Self::command`].
    pub fn exec<'a>(&self, options: impl Into<Exec<'a>>) -> Result<Output, HostError> {
        let options = options.into();
        // Each argument needs at least two quotes and a separator in the input frame.
        if options.args.len() > native::PY_INPUT as usize / 3 {
            return Err(HostError::Limit);
        }
        let mut argv = vec!["python3", "-c", options.source];
        argv.extend_from_slice(options.args);
        self.command(Command {
            argv: &argv,
            stdin: options.stdin,
            fuel: options.fuel,
            packages: options.packages,
        })
    }

    /// Run an argument vector starting with `python` or `python3`. No host search occurs.
    /// Pass `None` for the default budget of ten million units or the lower view ceiling.
    ///
    /// # Errors
    /// Rejects closed owners, missing grants, invalid commands, excess limits and bridge errors.
    pub fn command(&self, options: Command<'_>) -> Result<Output, HostError> {
        let view = self.0;
        view.js
            .shared
            .check()
            .map_err(|_closed| HostError::Closed)?;
        let grants = &view.js.grants;
        if !grants.allows("py") {
            return Err(HostError::Denied);
        }
        if !matches!(options.argv.first().copied(), Some("python" | "python3")) {
            return Err(HostError::Unsupported);
        }
        let fuel = options.fuel.unwrap_or(grants.fuel.min(10_000_000));
        if grants.memory < 4 << 20 || !(1..=grants.fuel).contains(&fuel) {
            return Err(HostError::Limit);
        }
        native::run_python(
            view,
            &Command {
                fuel: Some(fuel),
                ..options
            },
        )
    }
}

#[derive(Deserialize)]
#[serde(untagged)]
pub(crate) enum Step {
    Done(Output),
    File(Request),
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Read,
    Write,
    Append,
}

#[derive(Deserialize)]
pub(crate) struct Request {
    id: u32,
    kind: Kind,
    path: String,
    data: String,
}

#[derive(Serialize)]
pub(crate) struct Reply {
    id: u32,
    status: &'static str,
    data: String,
}

impl Request {
    pub(crate) fn answer(&self, fs: &files::Files) -> Result<Reply, HostError> {
        let (status, data) = match self.apply(fs) {
            Ok(text) => ("ok", text),
            Err(error @ (HostError::Closed | HostError::Limit)) => return Err(error),
            Err(HostError::NotFound) => ("missing", String::new()),
            Err(HostError::Denied | HostError::InvalidPath) => ("denied", String::new()),
            Err(_) => ("uncertain", String::new()),
        };
        Ok(Reply {
            id: self.id,
            status,
            data,
        })
    }

    fn apply(&self, fs: &files::Files) -> Result<String, HostError> {
        use files::{Commit, Mode};
        let path = self.path.as_bytes();
        let data = self.data.as_bytes();
        let result = match self.kind {
            Kind::Read => {
                let bytes = fs.read_file(path, Some((0, native::PY_INPUT + 1)))?;
                if bytes.len() > native::PY_INPUT as usize {
                    return Err(HostError::Limit);
                }
                return String::from_utf8(bytes).map_err(|_utf8| HostError::InvalidText);
            }
            Kind::Append => fs.append_file(path, data)?,
            Kind::Write => match fs.write_file(path, data, Mode::Create)? {
                Commit::Conflict => fs.write_file(path, data, Mode::Replace)?,
                result => result,
            },
        };
        match result {
            Commit::Committed { .. } => Ok(String::new()),
            _ => Err(HostError::Unsupported),
        }
    }
}
