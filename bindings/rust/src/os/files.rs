//! Private /work files. Versions identify one live machine, never a permission.
mod branch;
use super::{Create, HostError, Shared, native};
pub use branch::{Apply, Branch, Changes, Entry};
use std::num::NonZeroU32;
use std::sync::{Arc, Weak};

/// An explicit permission set grants only the listed capabilities.
#[derive(Clone, Default)]
pub struct Permissions {
    /// Allow direct commands to wait on the host clock. Defaults to false.
    pub clock: bool,
    /// Exact HTTPS hostnames. No network by default.
    pub net: Vec<String>,
    /// Readable paths and subtrees.
    pub read: Vec<String>,
    /// Writable paths and subtrees.
    pub write: Vec<String>,
}

/// One private volume revision.
#[derive(Clone, Debug)]
pub struct Version {
    machine: Weak<Shared>,
    incarnation: Option<[u8; 16]>,
    revision: u32,
}

impl PartialEq for Version {
    fn eq(&self, other: &Self) -> bool {
        self.revision == other.revision
            && self.incarnation == other.incarnation
            && (self.incarnation.is_some() || self.machine.ptr_eq(&other.machine))
    }
}
impl Eq for Version {}

impl Version {
    /// Save a stored observation with its original path and byte range for a retry.
    #[must_use]
    pub fn stored(&self) -> Option<([u8; 16], u32)> {
        self.incarnation.map(|id| (id, self.revision))
    }

    /// Rebuild an observation from the saved incarnation and revision. This grants no access.
    #[must_use]
    pub fn from_stored(incarnation: [u8; 16], revision: u32) -> Self {
        Self {
            machine: Weak::new(),
            incarnation: Some(incarnation),
            revision,
        }
    }
}

/// One outstanding guarded edit per stream, starting at sequence one.
#[derive(Clone, Copy)]
pub struct EditRequest<'a> {
    /// Stable caller stream name.
    pub stream: &'a str,
    /// Advance by one after consuming the previous reply.
    pub sequence: u32,
}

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

/// A unified diff changes all target files at one version or none of them.
#[derive(Debug, PartialEq, Eq)]
pub enum PatchCommit {
    /// The changed paths and volume version.
    Committed {
        /// Absolute byte paths.
        paths: Vec<Vec<u8>>,
        /// Version after this patch.
        version: Version,
    },
    /// The supplied version does not identify the current volume revision.
    Conflict,
    /// The unified diff is malformed.
    InvalidPatch,
    /// A file or hunk did not match.
    NoMatch,
}

/// Independent bounds on one directory walk.
#[derive(Clone, Copy)]
pub struct ScanLimits {
    /// Maximum entries to visit. Defaults to 16,384.
    pub max_entries: u32,
    /// Maximum bytes to scan. Defaults to 64 MiB.
    pub max_bytes: u32,
    /// Maximum records to return. Defaults to 4,096.
    pub max_results: u32,
}

impl Default for ScanLimits {
    fn default() -> Self {
        Self {
            max_entries: 16_384,
            max_bytes: 64 << 20,
            max_results: 4096,
        }
    }
}

/// Paths in byte order from one bounded glob.
#[derive(Debug, PartialEq, Eq)]
pub struct Glob {
    /// Absolute UTF-8 paths.
    pub paths: Vec<String>,
    /// A scan limit cut the walk short.
    pub truncated: bool,
}

/// Literal matches in path and byte order.
#[derive(Debug, PartialEq, Eq)]
pub struct Grep {
    /// Non-overlapping occurrences.
    pub matches: Vec<Match>,
    /// A scan limit cut the walk short.
    pub truncated: bool,
}

/// One literal occurrence in a UTF-8 file.
#[derive(Debug, PartialEq, Eq)]
pub struct Match {
    /// Canonical absolute name.
    pub path: String,
    /// One-based line number.
    pub line: u32,
    /// First matching byte.
    pub start_byte: u32,
    /// First excluded byte.
    pub end_byte: u32,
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
    pub retry: Option<EditRequest<'a>>,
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
    incarnation: Option<[u8; 16]>,
    // A command can retain scoped workspace rights without exposing direct file methods.
    pub(super) enabled: bool,
}

/// A read-only descriptor follows the file across rename and removal, not its name.
/// Restoration claims a new owner and invalidates the previous owner's descriptors.
pub struct Handle<'a> {
    files: &'a Files,
    id: Option<NonZeroU32>,
}

impl<'a> Handle<'a> {
    fn new(files: &'a Files, id: u32) -> Result<Self, HostError> {
        Ok(Self {
            files,
            id: Some(NonZeroU32::new(id).ok_or(HostError::Unsupported)?),
        })
    }

    /// Read from the shared cursor, or at an explicit offset without moving it.
    /// # Errors
    /// Rejects closed owners and exhausted capacity.
    pub fn read(&self, length: u32, offset: Option<u64>) -> Result<Vec<u8>, HostError> {
        Ok(self.files.call(self.read_request(length, offset)?)?.data)
    }

    /// Fill the start of `buffer` and return the byte count, or zero at EOF.
    /// A short read leaves the tail unchanged. Only `None` advances the shared cursor.
    /// # Errors
    /// Rejects closed owners and buffers longer than `u32::MAX` bytes.
    pub fn read_into(&self, buffer: &mut [u8], offset: Option<u64>) -> Result<u32, HostError> {
        let length = u32::try_from(buffer.len()).map_err(|_overflow| HostError::Limit)?;
        let request = self.read_request(length, offset)?;
        self.files
            .with_volume(|volume, access| volume.read_into(access, request, buffer))
    }

    fn read_request(
        &self,
        length: u32,
        offset: Option<u64>,
    ) -> Result<Request<'static>, HostError> {
        Ok(Request {
            op: 22,
            revision: self.id.ok_or(HostError::Closed)?.get(),
            start: u32::try_from(offset.unwrap_or(0)).unwrap_or(u32::MAX),
            whole: offset.is_some(),
            end: length,
            ..Request::default()
        })
    }

    /// Open another descriptor with the same file and cursor.
    /// # Errors
    /// Rejects closed owners and exhausted descriptor capacity.
    pub fn dup(&self) -> Result<Self, HostError> {
        let reply = self.files.call(Request {
            op: 23,
            revision: self.id.ok_or(HostError::Closed)?.get(),
            ..Request::default()
        })?;
        Self::new(self.files, reply.count)
    }

    /// Release this descriptor without closing duplicates. Drop also releases it on early return.
    /// # Errors
    /// Reports a closed owner.
    pub fn close(mut self) -> Result<(), HostError> {
        self.release()
    }

    fn release(&mut self) -> Result<(), HostError> {
        if let Some(id) = self.id.take() {
            self.files.call(Request {
                op: 24,
                revision: id.get(),
                ..Request::default()
            })?;
        }
        Ok(())
    }
}

impl Drop for Handle<'_> {
    fn drop(&mut self) {
        let _ = self.release();
    }
}

fn word(data: &mut &[u8]) -> Result<u32, HostError> {
    let (bytes, rest) = data
        .split_first_chunk::<4>()
        .ok_or(HostError::Unsupported)?;
    *data = rest;
    Ok(u32::from_le_bytes(*bytes))
}

fn records<T>(
    reply: &native::Reply,
    decode: impl Fn(&[u8], &mut &[u8]) -> Result<T, HostError>,
) -> Result<Vec<T>, HostError> {
    let mut data = reply.data.as_slice();
    let mut result = Vec::new();
    for _ in 0..reply.count {
        let len = word(&mut data)?;
        let (path, rest) = data
            .split_at_checked(len as usize)
            .ok_or(HostError::Unsupported)?;
        data = rest;
        result.push(decode(path, &mut data)?);
    }
    if !data.is_empty() {
        return Err(HostError::Unsupported);
    }
    Ok(result)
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
            incarnation: None,
        }
    }

    pub(super) fn install(
        shared: Arc<Shared>,
        options: Create,
        restore: bool,
    ) -> Result<Self, HostError> {
        shared.lock().volume = Some(native::Volume::open()?);
        let mut root = Self {
            shared,
            enabled: true,
            incarnation: None,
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
        if let Some(store) = options.store {
            let mut access = Access {
                cwd: options.cwd.unwrap_or_else(|| "/work".into()),
                read: "/work".into(),
                write: "/work".into(),
            };
            if let Some(p) = options.permissions {
                access.read = roots(&p.read)?;
                access.write = roots(&p.write)?;
            }
            root.incarnation = Some(
                root.shared
                    .lock()
                    .volume
                    .as_mut()
                    .ok_or(HostError::Denied)?
                    .attach(
                        store,
                        options.id.as_deref().ok_or(HostError::Unsupported)?,
                        &access,
                        restore,
                    )?,
            );
            root.access = Some(Arc::new(access));
            return Ok(root);
        }
        root.scope(options.cwd, options.permissions)
    }

    pub(super) fn scope(
        &self,
        cwd: Option<String>,
        permissions: Option<Permissions>,
    ) -> Result<Self, HostError> {
        let mut access = self.access.clone();
        if access.is_none()
            && cwd.is_none()
            && permissions
                .as_ref()
                .is_some_and(|p| p.read.is_empty() && p.write.is_empty())
        {
            return Ok(Self::disabled(Arc::clone(&self.shared)));
        }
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
            incarnation: self.incarnation,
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

    /// Open a private file for reading under this view's grants.
    /// # Errors
    /// Rejects denied, closed or missing paths and exhausted descriptor capacity.
    pub fn open(&self, path: &[u8]) -> Result<Handle<'_>, HostError> {
        let reply = self.call(Request {
            op: 21,
            path,
            ..Request::default()
        })?;
        Handle::new(self, reply.count)
    }

    /// Rename a private file. The source requires read and write, the destination requires write.
    /// # Errors
    /// Rejects denied, invalid or missing paths and closed owners.
    pub fn rename(&self, path: &[u8], to: &[u8]) -> Result<(), HostError> {
        self.call(Request {
            op: 19,
            path,
            a: to,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Remove the name without closing open descriptors.
    /// # Errors
    /// Rejects denied, invalid or missing paths and closed owners.
    pub fn rm(&self, path: &[u8]) -> Result<(), HostError> {
        self.call(Request {
            op: 20,
            path,
            ..Request::default()
        })?;
        Ok(())
    }

    fn scan(
        &self,
        op: u32,
        path: &str,
        query: &str,
        limits: ScanLimits,
    ) -> Result<native::Reply, HostError> {
        self.call(Request {
            op,
            path: path.as_bytes(),
            a: query.as_bytes(),
            revision: limits.max_entries,
            start: limits.max_bytes,
            end: limits.max_results,
            ..Request::default()
        })
    }

    /// Match a relative pattern with `*`, `?` and `**/` under a private directory.
    /// # Errors
    /// Rejects denied, invalid or missing directories and closed owners.
    pub fn glob(&self, path: &str, pattern: &str, limits: ScanLimits) -> Result<Glob, HostError> {
        let reply = self.scan(16, path, pattern, limits)?;
        Ok(Glob {
            paths: records(&reply, |name, _| {
                String::from_utf8(name.to_vec()).map_err(|_utf8| HostError::InvalidPath)
            })?,
            truncated: !reply.whole,
        })
    }

    /// Search UTF-8 files for literal text under a private directory.
    /// # Errors
    /// Rejects empty text, denied, invalid or missing directories and closed owners.
    pub fn grep(&self, path: &str, text: &str, limits: ScanLimits) -> Result<Grep, HostError> {
        let reply = self.scan(17, path, text, limits)?;
        Ok(Grep {
            matches: records(&reply, |name, data| {
                Ok(Match {
                    path: String::from_utf8(name.to_vec())
                        .map_err(|_utf8| HostError::InvalidPath)?,
                    line: word(data)?,
                    start_byte: word(data)?,
                    end_byte: word(data)?,
                })
            })?,
            truncated: !reply.whole,
        })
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
                incarnation: self.incarnation,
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

    fn owns(&self, version: &Version) -> bool {
        self.incarnation == version.incarnation
            && (self.incarnation.is_some() || version.machine.as_ptr() == Arc::as_ptr(&self.shared))
    }

    fn revision(&self, version: &Version) -> u32 {
        if self.owns(version) {
            version.revision
        } else {
            0
        }
    }

    fn change(&self, mut request: Request<'_>, file: Option<&File>) -> Result<Commit, HostError> {
        if let Some(file) = file {
            request.revision = self.revision(&file.version);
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
                    incarnation: self.incarnation,
                    revision: r.revision,
                },
            },
            1 => Commit::Conflict,
            2 => Commit::NoMatch,
            3 => Commit::Ambiguous,
            _ => return Err(HostError::Unsupported),
        })
    }

    /// Apply a unified diff to existing files under `path` at one volume version.
    /// # Errors
    /// Rejects denied or invalid paths, closed owners and exhausted capacity.
    pub fn apply_patch(
        &self,
        path: &str,
        if_version: &Version,
        patch: &str,
    ) -> Result<PatchCommit, HostError> {
        let reply = self.call(Request {
            op: 18,
            revision: self.revision(if_version),
            path: path.as_bytes(),
            a: patch.as_bytes(),
            ..Request::default()
        })?;
        Ok(match reply.status {
            0 => PatchCommit::Committed {
                paths: records(&reply, |name, _| Ok(name.to_vec()))?,
                version: Version {
                    machine: Arc::downgrade(&self.shared),
                    incarnation: self.incarnation,
                    revision: reply.revision,
                },
            },
            1 => PatchCommit::Conflict,
            2 => PatchCommit::NoMatch,
            16 => PatchCommit::InvalidPatch,
            _ => return Err(HostError::Unsupported),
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
        self.edit_with_request(file, old_text, new_text, replace_all, None)
    }

    /// Supply the identical observation and request on retry to recover the original result.
    /// # Errors
    /// A request requires a store and a contiguous sequence within its stream.
    pub fn edit_with_request(
        &self,
        file: &File,
        old_text: &str,
        new_text: &str,
        replace_all: bool,
        retry: Option<EditRequest<'_>>,
    ) -> Result<Commit, HostError> {
        self.change(
            Request {
                retry,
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
