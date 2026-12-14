//! Private /work files. Versions identify one live machine, never a permission.
mod branch;
use super::{Create, HostError, Shared, native};
pub use branch::{Apply, Branch, Changes, Entry};
use std::sync::{Arc, Weak};

/// An explicit permission set grants only the listed absolute roots.
#[derive(Default)]
pub struct Permissions {
    /// Readable paths and subtrees.
    pub read: Vec<String>,
    /// Writable paths and subtrees.
    pub write: Vec<String>,
}

/// One private volume revision.
#[derive(Clone, Debug)]
pub struct Version {
    machine: Weak<Shared>,
    revision: u32,
}

impl PartialEq for Version {
    fn eq(&self, other: &Self) -> bool {
        self.machine.ptr_eq(&other.machine) && self.revision == other.revision
    }
}
impl Eq for Version {}

/// One line window at a version. Byte positions are half-open.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct File {
    /// Canonical absolute name.
    pub path: String,
    /// The volume revision at read time.
    pub version: Version,
    /// First observed byte.
    pub start_byte: u32,
    /// First excluded byte.
    pub end_byte: u32,
    /// Whether the window covers the whole file.
    pub whole: bool,
}

/// Text and its observation, captured under one lock.
#[derive(Debug, PartialEq, Eq)]
pub struct Text {
    /// File to pass to a guarded write.
    pub file: File,
    /// Exact UTF-8 text.
    pub text: String,
    /// One-based first line requested.
    pub start_line: u32,
    /// Number of complete lines returned.
    pub line_count: u32,
    /// A resource limit shortened the window.
    pub truncated: bool,
}

/// A mutation either publishes the new version or leaves all files unchanged.
#[derive(Debug, PartialEq, Eq)]
pub enum Commit {
    /// The changed path and volume version.
    Committed {
        /// Absolute byte paths.
        paths: [Vec<u8>; 1],
        /// Version after this mutation.
        version: Version,
    },
    /// Stale observation or name already in use.
    Conflict,
    /// Multiple non-overlapping matches.
    Ambiguous,
    /// No exact match.
    NoMatch,
}

/// Byte writes require an explicit mode.
#[derive(Clone, Copy)]
pub enum Mode {
    /// Never overwrite an existing file.
    Create,
    /// Replace an existing file without a version check.
    Replace,
}

/// Text replacement requires a whole-file observation.
#[derive(Clone, Copy)]
pub enum Target<'a> {
    /// Create only if absent.
    Path(&'a str),
    /// Replace only at this version.
    File(&'a File),
}

#[derive(Clone)]
pub(crate) struct Access {
    pub cwd: String,
    pub read: String,
    pub write: String,
}

#[derive(Clone, Copy, Default)]
pub(crate) struct Request<'a> {
    pub op: u32,
    pub revision: u32,
    pub start: u32,
    pub end: u32,
    pub whole: bool,
    pub path: &'a [u8],
    pub a: &'a [u8],
    pub b: &'a [u8],
}

/// Direct access to the owner's private volume. Dropping the owner closes this view.
pub struct Files {
    pub(super) shared: Arc<Shared>,
    pub(super) access: Option<Arc<Access>>,
    // A command can retain scoped workspace rights without exposing direct file methods.
    pub(super) enabled: bool,
}

fn roots(paths: &[String]) -> Result<String, HostError> {
    let mut joined = String::new();
    for path in paths {
        if path.is_empty() || path.contains('\0') {
            return Err(HostError::InvalidPath);
        }
        if !joined.is_empty() {
            joined.push('\0');
        }
        if joined.len() + path.len() > 8192 {
            return Err(HostError::Limit);
        }
        joined.push_str(path);
    }
    Ok(joined)
}

impl Files {
    pub(super) fn disabled(shared: Arc<Shared>) -> Self {
        Self {
            shared,
            access: None,
            enabled: false,
        }
    }

    pub(super) fn install(shared: Arc<Shared>, options: Create) -> Result<Self, HostError> {
        shared.lock().volume = Some(native::Volume::open()?);
        let root = Self {
            shared,
            enabled: true,
            access: Some(Arc::new(Access {
                cwd: "/work".into(),
                read: "/work".into(),
                write: "/work".into(),
            })),
        };
        for (path, data) in options.files {
            root.call(Request {
                op: 1,
                path: path.as_bytes(),
                a: &data,
                ..Request::default()
            })?;
        }
        root.scope(options.cwd, options.permissions)
    }

    pub(super) fn scope(
        &self,
        cwd: Option<String>,
        permissions: Option<Permissions>,
    ) -> Result<Self, HostError> {
        let mut access = self.access.clone();
        if cwd.is_some() || permissions.is_some() {
            let mut child = access.as_deref().ok_or(HostError::Denied)?.clone();
            if let Some(path) = cwd {
                child.cwd = path;
            }
            if let Some(p) = permissions {
                child.read = roots(&p.read)?;
                child.write = roots(&p.write)?;
            }
            let request = Request {
                op: 0,
                path: child.cwd.as_bytes(),
                a: child.read.as_bytes(),
                b: child.write.as_bytes(),
                ..Request::default()
            };
            self.with_workspace(|volume, parent| volume.call(parent, request))?;
            access = Some(Arc::new(child));
        }
        Ok(Self {
            shared: Arc::clone(&self.shared),
            access,
            enabled: self.enabled,
        })
    }

    fn call(&self, r: Request<'_>) -> Result<native::Reply, HostError> {
        self.with_volume(|volume, access| volume.call(access, r))
    }

    fn with_volume<T>(
        &self,
        run: impl FnOnce(&mut native::Volume, &Access) -> Result<T, HostError>,
    ) -> Result<T, HostError> {
        self.with_workspace(|volume, access| {
            if !self.enabled {
                return Err(HostError::Denied);
            }
            run(volume, access)
        })
    }

    fn with_workspace<T>(
        &self,
        run: impl FnOnce(&mut native::Volume, &Access) -> Result<T, HostError>,
    ) -> Result<T, HostError> {
        let mut active = self.shared.lock();
        if active.closed {
            return Err(HostError::Closed);
        }
        let access = self.access.as_ref().ok_or(HostError::Denied)?;
        run(active.volume.as_mut().ok_or(HostError::Denied)?, access)
    }

    /// Copy up to `length` bytes at `offset`, or the whole file without a range.
    /// # Errors
    /// Rejects denied, closed or missing paths.
    pub fn read_file(&self, path: &[u8], range: Option<(u64, u32)>) -> Result<Vec<u8>, HostError> {
        let (offset, end) = range.unwrap_or((0, u32::MAX));
        Ok(self
            .call(Request {
                op: 2,
                path,
                start: u32::try_from(offset).unwrap_or(u32::MAX),
                end,
                ..Request::default()
            })?
            .data)
    }

    /// Read `(start_line, line_count)` or the entire file.
    /// # Errors
    /// Also rejects invalid UTF-8 and zero-based ranges.
    pub fn read_text(&self, path: &str, lines: Option<(u32, u32)>) -> Result<Text, HostError> {
        let (start, end) = lines.unwrap_or((1, u32::MAX));
        let reply = self.call(Request {
            op: 3,
            path: path.as_bytes(),
            start,
            end,
            ..Request::default()
        })?;
        let file = File {
            path: String::from_utf8(reply.path).map_err(|_utf8| HostError::InvalidPath)?,
            version: Version {
                machine: Arc::downgrade(&self.shared),
                revision: reply.revision,
            },
            whole: reply.whole,
            start_byte: reply.start,
            end_byte: reply.start
                + u32::try_from(reply.data.len()).map_err(|_overflow| HostError::Limit)?,
        };
        Ok(Text {
            file,
            text: String::from_utf8(reply.data).map_err(|_utf8| HostError::InvalidText)?,
            start_line: start,
            line_count: reply.count,
            truncated: false,
        })
    }

    fn change(&self, mut request: Request<'_>, file: Option<&File>) -> Result<Commit, HostError> {
        if let Some(file) = file {
            if file.version.machine.as_ptr() == Arc::as_ptr(&self.shared) {
                request.revision = file.version.revision;
            }
            request.whole = file.whole;
            request.start = file.start_byte;
            request.end = file.end_byte;
        }
        let r = self.call(request)?;
        Ok(match r.status {
            0 => Commit::Committed {
                paths: [r.path],
                version: Version {
                    machine: Arc::downgrade(&self.shared),
                    revision: r.revision,
                },
            },
            1 => Commit::Conflict,
            2 => Commit::NoMatch,
            _ => Commit::Ambiguous,
        })
    }

    /// Append at EOF or create the file.
    /// # Errors
    /// Rejects closed or denied writes, absent parents and exhausted capacity.
    pub fn append_file(&self, path: &[u8], data: &[u8]) -> Result<Commit, HostError> {
        self.change(
            Request {
                op: 4,
                path,
                a: data,
                ..Request::default()
            },
            None,
        )
    }

    /// Create or unconditionally replace a file.
    /// # Errors
    /// Rejects invalid paths, missing replacement targets and capacity failures.
    pub fn write_file(&self, path: &[u8], data: &[u8], mode: Mode) -> Result<Commit, HostError> {
        self.change(
            Request {
                op: match mode {
                    Mode::Create => 9,
                    Mode::Replace => 10,
                },
                path,
                a: data,
                ..Request::default()
            },
            None,
        )
    }

    /// Create a new file or replace a whole observed file.
    /// # Errors
    /// Rejects partial references and denied writes.
    pub fn write_text(&self, target: Target<'_>, text: &str) -> Result<Commit, HostError> {
        let (op, path, file) = match target {
            Target::Path(path) => (5, path, None),
            Target::File(f) => (6, f.path.as_str(), Some(f)),
        };
        self.change(
            Request {
                op,
                path: path.as_bytes(),
                a: text.as_bytes(),
                ..Request::default()
            },
            file,
        )
    }

    /// Replace a unique match or every non-overlapping match in a whole file.
    /// # Errors
    /// Rejects invalid ranges, denied writes and empty patterns.
    pub fn edit(
        &self,
        file: &File,
        old_text: &str,
        new_text: &str,
        replace_all: bool,
    ) -> Result<Commit, HostError> {
        self.change(
            Request {
                op: if replace_all { 8 } else { 7 },
                path: file.path.as_bytes(),
                a: old_text.as_bytes(),
                b: new_text.as_bytes(),
                ..Request::default()
            },
            Some(file),
        )
    }
}
