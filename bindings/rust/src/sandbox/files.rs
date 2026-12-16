//! Private /work files. Versions identify one live machine, never a permission.
mod actions;
pub mod backend;
#[cfg(feature = "node")]
mod workspace;
use super::{Create, HostError, Shared, native};
use std::sync::{Arc, Weak};

/// Naming `read` or `write` replaces both file lists. `None` for `env` and `net` inherits.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Permissions {
    /// Readable paths and subtrees.
    pub read: Option<Vec<String>>,
    /// Writable paths and subtrees.
    pub write: Option<Vec<String>>,
    /// Keep only these environment variable names.
    pub env: Option<Vec<String>>,
    /// Exact hostnames that guest `fetch` may reach through [`crate::sandbox::network`].
    pub net: Option<Vec<String>>,
}

impl Permissions {
    // Only a value that names file roots replaces them. Env and net alone leave them unchanged.
    pub(crate) fn files(&self) -> Option<(&[String], &[String])> {
        (self.read.is_some() || self.write.is_some()).then(|| {
            (
                self.read.as_deref().unwrap_or_default(),
                self.write.as_deref().unwrap_or_default(),
            )
        })
    }
}

/// Effective private roots.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Roots {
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

/// Select create-only, replace-only or Node's default write behavior.
#[derive(Clone, Copy)]
pub enum Mode {
    /// Never overwrite an existing file.
    Create,
    /// Replace an existing file without a version check.
    Replace,
    /// Create a missing file or overwrite its contents.
    Upsert,
}

/// File types on the private volume.
#[derive(Clone, Copy, Debug, PartialEq, Eq, serde::Serialize)]
#[serde(rename_all = "lowercase")]
pub enum FileType {
    /// A regular file.
    File,
    /// A directory.
    Directory,
    /// A symbolic link, which only [`Files::lstat`] and directory listings report.
    Symlink,
}

/// Metadata for one canonical byte path, with Node's `Stats` fields. Times are milliseconds
/// since the Unix epoch. Writes stamp the sandbox's clock, or the host's without one.
#[derive(Debug, PartialEq)]
pub struct Stat {
    /// Absolute path.
    pub path: Vec<u8>,
    /// Bytes of a file or of a link's target. Directories report 0.
    pub size: u32,
    /// Kind of entry.
    pub kind: FileType,
    /// The `st_mode` type and permission bits, such as `0o100644`.
    pub mode: u32,
    /// Names of a file, or 2 plus the subdirectories of a directory.
    pub nlink: u32,
    /// User id.
    pub uid: u32,
    /// Group id.
    pub gid: u32,
    /// Last access. Reads leave it unchanged.
    pub atime_ms: f64,
    /// Last change of the bytes.
    pub mtime_ms: f64,
    /// Last change of the bytes or the metadata.
    pub ctime_ms: f64,
    /// Creation.
    pub birthtime_ms: f64,
}

/// Milliseconds as nanoseconds, exact for whole milliseconds, as the volume stores times.
#[expect(
    clippy::cast_possible_truncation,
    reason = "the clamp bounds both parts to i64, and the fraction is below one million"
)]
fn nanoseconds(ms: f64) -> Result<i64, HostError> {
    if !ms.is_finite() || ms.abs() > 9.2e12 {
        return Err(HostError::InvalidRange);
    }
    let whole = ms.trunc();
    Ok(whole as i64 * 1_000_000 + ((ms - whole) * 1e6).round() as i64)
}

#[expect(
    clippy::cast_precision_loss,
    reason = "whole milliseconds below 2^53 convert exactly"
)]
fn milliseconds(ns: i64) -> f64 {
    (ns / 1_000_000) as f64 + (ns % 1_000_000) as f64 / 1e6
}

/// The current time of the host's wall clock in milliseconds.
#[cfg(not(all(target_arch = "wasm32", target_os = "unknown")))]
fn system_ms() -> f64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0.0, |elapsed| elapsed.as_secs_f64() * 1000.0)
}

/// The installed `WasmHost` clock, since `SystemTime::now` traps on bare Wasm.
#[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
fn system_ms() -> f64 {
    crate::native::wall_ms()
}

/// A child name and type from a directory listing.
#[derive(Debug, PartialEq, Eq)]
pub struct Dirent {
    /// Basename without the parent path.
    pub name: Vec<u8>,
    /// Kind of entry.
    pub kind: FileType,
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
    /// Milliseconds since the Unix epoch that writes stamp.
    pub time: Option<f64>,
}

/// Direct access to the owner's private volume. Dropping the owner closes this view.
#[derive(Clone)]
pub struct Files {
    shared: Arc<Shared>,
    pub(super) branch: super::Branch,
    pub(super) access: Option<Arc<Access>>,
    incarnation: Option<[u8; 16]>,
    /// Charges each operation of a handler's view to its run's shared call budget.
    pub(super) meter: Option<Meter>,
    /// Milliseconds that replace the sandbox's clock. Node `fs` in a cell sends its own.
    pub(super) time: Option<f64>,
}

/// Admits one file operation against a shared budget.
pub(super) type Meter = Arc<dyn Fn() -> Result<(), HostError> + Send + Sync>;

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

/// One script for [`Files::script`]: its source and the limits it runs under.
#[derive(Clone, Copy)]
pub(super) struct Script<'a> {
    pub(super) source: &'a str,
    pub(super) fuel: u64,
    pub(super) memory: u32,
}

impl Files {
    pub(super) fn disabled(shared: Arc<Shared>) -> Self {
        Self {
            shared,
            branch: super::Branch::default(),
            access: None,
            incarnation: None,
            meter: None,
            time: None,
        }
    }

    pub(super) fn install(
        shared: Arc<Shared>,
        options: Create,
        restore: bool,
        fs: super::FsOptions,
    ) -> Result<Self, HostError> {
        let mut volume = native::Volume::open()?;
        let top = fs.root.unwrap_or_else(|| "/work".into());
        match fs.backend {
            Some(_) if options.store.is_some() => return Err(HostError::Unsupported),
            Some(backend) => volume.serve(backend, &top)?,
            None if top != "/work" => return Err(HostError::Unsupported),
            None => {}
        }
        shared.lock().volume = Some(volume);
        let mut root = Self {
            shared,
            branch: super::Branch::default(),
            incarnation: None,
            meter: None,
            time: None,
            access: Some(Arc::new(Access {
                cwd: top.clone(),
                read: top.clone(),
                write: top,
            })),
        };
        for (path, data) in options.files {
            root.call(Request {
                op: crate::abi::op::SEED,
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
            if let Some((read, write)) = options.permissions.as_ref().and_then(Permissions::files) {
                access.read = roots(read)?;
                access.write = roots(write)?;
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
        let permissions = options.permissions.filter(|p| p.files().is_some());
        root.scope(options.cwd, permissions.as_ref(), true)
    }

    pub(super) fn scope(
        &self,
        cwd: Option<String>,
        permissions: Option<&Permissions>,
        enabled: bool,
    ) -> Result<Self, HostError> {
        let mut access = self.access.clone();
        if cwd.is_some() || permissions.is_some() {
            let mut child = access.as_deref().ok_or(HostError::Denied)?.clone();
            if let Some(path) = cwd {
                child.cwd = path;
            }
            if let Some((read, write)) = permissions.and_then(Permissions::files) {
                child.read = roots(read)?;
                child.write = roots(write)?;
            }
            self.call(Request {
                op: crate::abi::op::SCOPE,
                path: child.cwd.as_bytes(),
                a: child.read.as_bytes(),
                b: child.write.as_bytes(),
                ..Request::default()
            })?;
            access = Some(Arc::new(child));
        }
        Ok(Self {
            shared: Arc::clone(&self.shared),
            branch: self.branch.clone(),
            incarnation: self.incarnation,
            access: if enabled { access } else { None },
            meter: self.meter.clone(),
            time: self.time,
        })
    }

    /// Run one script with this view's access, or only check the view when `script` is none.
    pub(super) fn script(&self, script: Option<Script<'_>>) -> Result<native::Script, HostError> {
        let mut active = self.shared.lock();
        if active.closed || self.branch.revoked() {
            return Err(HostError::Closed);
        }
        let Some(Script {
            source,
            fuel,
            memory,
        }) = script
        else {
            return Ok(native::Script::default());
        };
        active
            .volume
            .as_mut()
            .ok_or(HostError::Unsupported)?
            .script(self.access.as_deref(), source, fuel, memory)
    }

    fn call(&self, mut r: Request<'_>) -> Result<native::Reply, HostError> {
        // Read the clock before the lock, since a host clock may call back into the sandbox.
        if r.time.is_none() {
            r.time = Some(self.time.unwrap_or_else(|| {
                self.shared
                    .journal
                    .as_ref()
                    .and_then(|journal| journal.clock.as_ref())
                    .map_or_else(system_ms, |clock| (clock.wall)())
            }));
        }
        let mut active = self.shared.lock();
        if active.closed || self.branch.revoked() {
            return Err(HostError::Closed);
        }
        let access = self.access.as_ref().ok_or(HostError::Denied)?;
        // Registering a narrower view is not a file operation.
        if r.op != 0
            && let Some(meter) = &self.meter
        {
            meter()?;
        }
        active
            .volume
            .as_mut()
            .ok_or(HostError::Denied)?
            .call(access, r)
    }

    /// Inspect a file or directory without reading its contents, following every link.
    /// # Errors
    /// Rejects closed views, missing, invalid or denied paths, and a chain of more than 40
    /// links with [`HostError::Loop`].
    pub fn stat(&self, path: &[u8]) -> Result<Stat, HostError> {
        self.describe(crate::abi::op::STAT, path)
    }

    /// Describe a final symbolic link itself instead of its target.
    /// # Errors
    /// Returns the same errors as [`Self::stat`].
    pub fn lstat(&self, path: &[u8]) -> Result<Stat, HostError> {
        self.describe(crate::abi::op::LSTAT, path)
    }

    fn describe(&self, op: u32, path: &[u8]) -> Result<Stat, HostError> {
        let r = self.call(Request {
            op,
            path,
            ..Request::default()
        })?;
        let [atime, mtime, ctime, birthtime] = r.times;
        Ok(Stat {
            path: r.path,
            size: r.count,
            kind: match r.mode & 0o170_000 {
                0o040_000 => FileType::Directory,
                0o120_000 => FileType::Symlink,
                _ => FileType::File,
            },
            mode: r.mode,
            nlink: r.nlink,
            uid: r.uid,
            gid: r.gid,
            atime_ms: milliseconds(atime),
            mtime_ms: milliseconds(mtime),
            ctime_ms: milliseconds(ctime),
            birthtime_ms: milliseconds(birthtime),
        })
    }

    /// Replace the permission bits, such as `0o755`, and keep the type bits.
    /// # Errors
    /// Rejects missing or denied paths, and a backend with [`HostError::Unsupported`].
    pub fn chmod(&self, path: &[u8], mode: u32) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::CHMOD,
            path,
            start: mode & 0o7777,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Store the owner and group. The volume enforces no ownership.
    /// # Errors
    /// Returns the same errors as [`Self::chmod`].
    pub fn chown(&self, path: &[u8], uid: u32, gid: u32) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::CHOWN,
            path,
            start: uid,
            end: gid,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Set the access and modification times in milliseconds since the Unix epoch.
    /// # Errors
    /// Returns the same errors as [`Self::chmod`], and rejects a time that is not finite or
    /// lies past the year 2262 with [`HostError::InvalidRange`].
    pub fn utimes(&self, path: &[u8], atime_ms: f64, mtime_ms: f64) -> Result<(), HostError> {
        self.set_times(path, atime_ms, mtime_ms, false)
    }

    /// Set the times of a final symbolic link itself, as Node's `lutimes` does.
    /// # Errors
    /// Returns the same errors as [`Self::utimes`].
    pub fn lutimes(&self, path: &[u8], atime_ms: f64, mtime_ms: f64) -> Result<(), HostError> {
        self.set_times(path, atime_ms, mtime_ms, true)
    }

    fn set_times(
        &self,
        path: &[u8],
        atime_ms: f64,
        mtime_ms: f64,
        link: bool,
    ) -> Result<(), HostError> {
        let mut times = [0; 16];
        let (atime, mtime) = times.split_at_mut(8);
        atime.copy_from_slice(&nanoseconds(atime_ms)?.to_le_bytes());
        mtime.copy_from_slice(&nanoseconds(mtime_ms)?.to_le_bytes());
        self.call(Request {
            op: crate::abi::op::UTIMES,
            whole: link,
            path,
            b: &times,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Create a symbolic link at `path` that points to `target`, in Node's argument order.
    /// Resolution checks the grants of the target, never those of the link.
    /// # Errors
    /// Rejects an existing path, a missing parent and denied writes.
    pub fn symlink(&self, target: &[u8], path: &[u8]) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::SYMLINK,
            path,
            a: target,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Return the target a symbolic link stores.
    /// # Errors
    /// Rejects missing or denied paths, and an entry that is not a link with
    /// [`HostError::InvalidPath`].
    pub fn readlink(&self, path: &[u8]) -> Result<Vec<u8>, HostError> {
        Ok(self
            .call(Request {
                op: crate::abi::op::READLINK,
                path,
                ..Request::default()
            })?
            .data)
    }

    /// Add the name `dest` for the file at `path`. Both names share bytes and metadata.
    /// # Errors
    /// Rejects directories, an existing destination and denied paths.
    pub fn link(&self, path: &[u8], dest: &[u8]) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::LINK,
            path,
            a: dest,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Check whether the view can inspect this path.
    /// # Errors
    /// Returns the same errors as [`Self::stat`].
    pub fn access(&self, path: &[u8]) -> Result<(), HostError> {
        self.stat(path).map(|_| ())
    }

    /// Resolve an existing name to an absolute path.
    /// # Errors
    /// Returns the same errors as [`Self::stat`].
    pub fn realpath(&self, path: &[u8]) -> Result<Vec<u8>, HostError> {
        Ok(self.stat(path)?.path)
    }

    fn names(&self, op: u32, path: &[u8]) -> Result<Vec<Vec<u8>>, HostError> {
        let reply = self.call(Request {
            op,
            path,
            ..Request::default()
        })?;
        Ok(reply
            .data
            .split(|&b| b == 0)
            .filter(|s| !s.is_empty())
            .map(<[u8]>::to_vec)
            .collect())
    }

    /// List sorted child basenames as bytes, without a UTF-8 conversion.
    /// # Errors
    /// Rejects closed views and absent, non-directory or denied paths.
    pub fn readdir(&self, path: &[u8]) -> Result<Vec<Vec<u8>>, HostError> {
        self.names(crate::abi::op::LIST, path)
    }

    /// Inspect each child in directory order. A symbolic link reports itself.
    /// # Errors
    /// Returns listing errors or a lookup error if a child disappears.
    pub fn readdir_with_file_types(&self, path: &[u8]) -> Result<Vec<Dirent>, HostError> {
        let mut parent = self.realpath(path)?;
        parent.push(b'/');
        let start = parent.len();
        self.readdir(path)?
            .into_iter()
            .map(|name| {
                parent.truncate(start);
                parent.extend_from_slice(&name);
                let kind = self.lstat(&parent)?.kind;
                Ok(Dirent { name, kind })
            })
            .collect()
    }

    /// List relative names that match the volume pattern.
    /// # Errors
    /// Rejects closed views and invalid or denied patterns.
    pub fn glob(&self, pattern: &[u8]) -> Result<Vec<Vec<u8>>, HostError> {
        self.names(crate::abi::op::GLOB, pattern)
    }

    /// Create a directory and optionally its missing parents.
    /// # Errors
    /// Rejects denied writes, unavailable parents and name collisions.
    pub fn mkdir(&self, path: &[u8], recursive: bool) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::MKDIR,
            path,
            whole: recursive,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Create a unique directory and return its absolute name.
    /// # Errors
    /// Rejects denied writes, invalid prefixes and exhausted capacity.
    pub fn mkdtemp(&self, prefix: &[u8]) -> Result<Vec<u8>, HostError> {
        Ok(self
            .call(Request {
                op: crate::abi::op::MKDTEMP,
                path: prefix,
                ..Request::default()
            })?
            .path)
    }

    /// Move an entry within the volume.
    /// # Errors
    /// Rejects denied paths, unavailable parents and incompatible destinations.
    pub fn rename(&self, path: &[u8], dest: &[u8]) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::RENAME,
            path,
            a: dest,
            ..Request::default()
        })?;
        Ok(())
    }

    fn remove(&self, path: &[u8], recursive: bool, flags: u32) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::REMOVE,
            path,
            whole: recursive,
            start: flags,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Remove an entry. Force ignores a missing path.
    /// # Errors
    /// Rejects denied paths and directories without recursive removal.
    pub fn rm(&self, path: &[u8], recursive: bool, force: bool) -> Result<(), HostError> {
        self.remove(path, recursive, u32::from(force))
    }

    /// Remove a regular file.
    /// # Errors
    /// Rejects directories and missing or denied paths.
    pub fn unlink(&self, path: &[u8]) -> Result<(), HostError> {
        self.remove(path, false, 2)
    }

    /// Remove an empty directory or its whole subtree.
    /// # Errors
    /// Rejects files, denied paths and nonempty directories without recursion.
    pub fn rmdir(&self, path: &[u8], recursive: bool) -> Result<(), HostError> {
        self.remove(path, recursive, 4)
    }

    /// Copy a file, optionally refusing an existing destination.
    /// # Errors
    /// Rejects directories, denied paths, missing sources and exclusive collisions.
    pub fn copy_file(&self, path: &[u8], dest: &[u8], exclusive: bool) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::COPY,
            path,
            a: dest,
            start: u32::from(exclusive),
            ..Request::default()
        })?;
        Ok(())
    }

    /// Copy a file or, with recursion, a directory. Force allows replacement.
    /// # Errors
    /// Rejects missing sources, denied paths and invalid destinations.
    pub fn cp(
        &self,
        path: &[u8],
        dest: &[u8],
        recursive: bool,
        force: bool,
    ) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::COPY,
            path,
            a: dest,
            start: 2 | u32::from(!force),
            whole: recursive,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Resize a file, filling any extension with zero bytes.
    /// # Errors
    /// Rejects missing or denied files and exhausted capacity.
    pub fn truncate(&self, path: &[u8], length: u32) -> Result<(), HostError> {
        self.call(Request {
            op: crate::abi::op::TRUNCATE,
            path,
            start: length,
            ..Request::default()
        })?;
        Ok(())
    }

    /// Copy up to `length` bytes at `offset`, or the whole file without a range.
    /// # Errors
    /// Rejects denied, closed or missing paths.
    pub fn read_file(&self, path: &[u8], range: Option<(u64, u32)>) -> Result<Vec<u8>, HostError> {
        let (offset, end) = range.unwrap_or((0, u32::MAX));
        Ok(self
            .call(Request {
                op: crate::abi::op::READ,
                path,
                start: u32::try_from(offset).unwrap_or(u32::MAX),
                end,
                ..Request::default()
            })?
            .data)
    }

    /// Decode the whole file as Node does, replacing invalid UTF-8 with U+FFFD.
    /// # Errors
    /// Rejects inaccessible files. Use [`Self::read_text`] for strict UTF-8.
    pub fn read_file_utf8(&self, path: &[u8]) -> Result<String, HostError> {
        Ok(Self::decode(self.read_file(path, None)?))
    }

    fn decode(bytes: Vec<u8>) -> String {
        String::from_utf8(bytes)
            .unwrap_or_else(|e| String::from_utf8_lossy(e.as_bytes()).into_owned())
    }

    /// Read `(start_line, line_count)` or the entire file.
    /// # Errors
    /// Also rejects invalid UTF-8 and zero-based ranges.
    pub fn read_text(&self, path: &str, lines: Option<(u32, u32)>) -> Result<Text, HostError> {
        let (start, end) = lines.unwrap_or((1, u32::MAX));
        let reply = self.call(Request {
            op: crate::abi::op::TEXT,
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

    fn change(&self, mut request: Request<'_>, file: Option<&File>) -> Result<Commit, HostError> {
        if let Some(file) = file {
            if file.version.machine.as_ptr() == Arc::as_ptr(&self.shared)
                || (self.incarnation.is_some() && file.version.incarnation == self.incarnation)
            {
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
                    incarnation: self.incarnation,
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
                op: crate::abi::op::APPEND,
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
                    Mode::Create => crate::abi::op::PUT,
                    Mode::Replace => crate::abi::op::OVERWRITE,
                    Mode::Upsert => crate::abi::op::UPSERT,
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
