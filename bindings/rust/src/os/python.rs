//! Run Python against private files and, only inside a shell list, its live workspace.
use super::{HostError, View, files, mount, native};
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
        self.run(options, None)
    }

    pub(super) fn run(
        &self,
        options: Command<'_>,
        script: Option<&mut mount::Script<'_>>,
    ) -> Result<Output, HostError> {
        let view = self.0;
        view.check()?;
        let grants = &view.js.grants;
        if !grants.allows("py") {
            return Err(HostError::Denied);
        }
        if !matches!(options.argv.first().copied(), Some("python" | "python3")) {
            return Err(HostError::Unsupported);
        }
        let fuel = options.fuel.unwrap_or(grants.fuel.min(10_000_000));
        if grants.memory < 5 << 20 || !(1..=grants.fuel).contains(&fuel) {
            return Err(HostError::Limit);
        }
        native::run_python(
            view,
            &Command {
                fuel: Some(fuel),
                ..options
            },
            script,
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
    pub(crate) fn answer(
        self,
        fs: &files::Files,
        script: Option<&mut mount::Script<'_>>,
    ) -> Result<Reply, HostError> {
        let id = self.id;
        let result = match script {
            Some(script) if self.path == "/w" || self.path.starts_with("/w/") => self.live(script),
            _ => self.apply(fs),
        };
        let (status, data) = match result {
            Ok(text) => ("ok", text),
            Err(error @ (HostError::Closed | HostError::Limit | HostError::Mount(_))) => {
                return Err(error);
            }
            Err(HostError::NotFound) => ("missing", String::new()),
            Err(HostError::Denied | HostError::InvalidPath) => ("denied", String::new()),
            Err(_) => ("uncertain", String::new()),
        };
        Ok(Reply { id, status, data })
    }

    fn live(self, script: &mut mount::Script<'_>) -> Result<String, HostError> {
        let op = match self.kind {
            Kind::Read => mount::Op::Read,
            Kind::Append => mount::Op::Append,
            Kind::Write => mount::Op::Replace,
        };
        script
            .check(&self.path, op, self.data.as_bytes())
            .map_err(|error| match error {
                mount::Error::Denied | mount::Error::Invalid => HostError::Denied,
                _ => HostError::Mount(error),
            })?;
        let bytes = script
            .dispatch(op, self.path, self.data.into_bytes())
            .map_err(HostError::Mount)?
            .ok_or(HostError::NotFound)?;
        Self::text(bytes)
    }

    fn text(bytes: Vec<u8>) -> Result<String, HostError> {
        if bytes.len() > native::PY_INPUT as usize {
            return Err(HostError::Limit);
        }
        String::from_utf8(bytes).map_err(|_utf8| HostError::InvalidText)
    }

    fn apply(&self, fs: &files::Files) -> Result<String, HostError> {
        use files::{Commit, Mode};
        let path = self.path.as_bytes();
        let data = self.data.as_bytes();
        let result = match self.kind {
            Kind::Read => {
                let bytes = fs.read_file(path, Some((0, native::PY_INPUT + 1)))?;
                return Self::text(bytes);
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
