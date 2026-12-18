//! Private /work files through the core's host calls. A version names one machine
//! incarnation and its revision, never a permission.
pub mod backend;
pub mod live;
use super::HostError;
use crate::native::Handle;
use serde_json::{Value, json};
use std::{collections::BTreeMap, sync::Arc};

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

/// Effective private roots.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Roots {
    /// Readable paths and subtrees.
    pub read: Vec<String>,
    /// Writable paths and subtrees.
    pub write: Vec<String>,
}

/// One private volume revision: the machine's 16-byte incarnation and a revision number.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Version {
    incarnation: [u8; 16],
    revision: u32,
}

impl Version {
    /// Save an observation with its original path and byte range for a retry.
    #[must_use]
    pub const fn stored(&self) -> Option<([u8; 16], u32)> {
        Some((self.incarnation, self.revision))
    }

    /// Rebuild an observation from the saved incarnation and revision. This grants no access.
    #[must_use]
    pub const fn from_stored(incarnation: [u8; 16], revision: u32) -> Self {
        Self {
            incarnation,
            revision,
        }
    }

    // The core's token: 32 lowercase hex digits, a colon and the decimal revision.
    fn parse(token: &str) -> Self {
        let mut version = Self {
            incarnation: [0; 16],
            revision: 0,
        };
        if let Some((hex, revision)) = token.split_once(':') {
            for (i, byte) in version.incarnation.iter_mut().enumerate() {
                *byte = hex
                    .get(i * 2..i * 2 + 2)
                    .and_then(|pair| u8::from_str_radix(pair, 16).ok())
                    .unwrap_or_default();
            }
            version.revision = revision.parse().unwrap_or_default();
        }
        version
    }

    fn token(self) -> String {
        use std::fmt::Write;
        let mut text = String::with_capacity(48);
        for byte in self.incarnation {
            let _ = write!(text, "{byte:02x}");
        }
        let _ = write!(text, ":{}", self.revision);
        text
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

impl File {
    fn json(&self) -> Value {
        json!({
            "path": self.path,
            "version": self.version.token(),
            "startByte": self.start_byte,
            "endByte": self.end_byte,
            "whole": self.whole,
        })
    }

    fn parse(value: &Value) -> Self {
        Self {
            path: string(value.get("path")),
            version: Version::parse(
                value
                    .get("version")
                    .and_then(Value::as_str)
                    .unwrap_or_default(),
            ),
            start_byte: number(value.get("startByte")),
            end_byte: number(value.get("endByte")),
            whole: value
                .get("whole")
                .and_then(Value::as_bool)
                .unwrap_or_default(),
        }
    }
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

impl Commit {
    fn parse(value: &Value) -> Self {
        match value.get("status").and_then(Value::as_str) {
            Some("committed") => Self::Committed {
                paths: [bytes(value.get("paths").and_then(|paths| paths.get(0)))],
                version: Version::parse(
                    value
                        .get("version")
                        .and_then(Value::as_str)
                        .unwrap_or_default(),
                ),
            },
            Some("ambiguous") => Self::Ambiguous,
            Some("no-match") => Self::NoMatch,
            _ => Self::Conflict,
        }
    }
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

impl FileType {
    fn parse(value: Option<&Value>) -> Self {
        match value.and_then(Value::as_str) {
            Some("directory") => Self::Directory,
            Some("symlink") => Self::Symlink,
            _ => Self::File,
        }
    }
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

fn string(value: Option<&Value>) -> String {
    value.and_then(Value::as_str).unwrap_or_default().to_owned()
}

/// The core writes a path as a string when it is UTF-8 and as an array of bytes otherwise.
fn bytes(value: Option<&Value>) -> Vec<u8> {
    match value {
        Some(Value::String(text)) => text.as_bytes().to_vec(),
        Some(Value::Array(items)) => items
            .iter()
            .filter_map(|item| item.as_u64().and_then(|byte| u8::try_from(byte).ok()))
            .collect(),
        _ => Vec::new(),
    }
}

fn number(value: Option<&Value>) -> u32 {
    value
        .and_then(Value::as_u64)
        .and_then(|n| u32::try_from(n).ok())
        .unwrap_or_default()
}

fn float(value: Option<&Value>) -> f64 {
    value.and_then(Value::as_f64).unwrap_or_default()
}

// A path crosses as a string when it is UTF-8 and as its bytes otherwise.
fn path(bytes: &[u8]) -> Value {
    std::str::from_utf8(bytes).map_or_else(|_| bytes.to_vec().into(), Value::from)
}

fn names(value: &Value) -> Vec<Vec<u8>> {
    value
        .as_array()
        .map(|items| items.iter().map(|name| bytes(Some(name))).collect())
        .unwrap_or_default()
}

/// The private files of one view. Dropping the owner closes it.
#[derive(Clone)]
pub struct Files {
    handle: Arc<Handle>,
}

/// A read-only mount's edits, from [`Files::changes`] or for [`Files::apply`]. Paths are
/// absolute below the mount, and each list is sorted. Apply them in this order: the deletions
/// outside every move's target, then the moves, then the other deletions, then directories,
/// modes, files and links.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Changes {
    /// Each path removed from the backend's view, with everything below it.
    pub deleted: Vec<String>,
    /// Each directory made that the backend lacks.
    pub directories: Vec<String>,
    /// Each file written, with its bytes.
    pub files: BTreeMap<String, Vec<u8>>,
    /// Each symbolic link made, with its target.
    pub links: BTreeMap<String, String>,
    /// Each permission change: a written file's bits other than `0o644`, and a directory's
    /// that differ from the backend's, or from `0o755` for a directory made.
    pub modes: BTreeMap<String, u32>,
    /// Each directory a rename moved, by its new path, with the backend's path it shows.
    pub moved: BTreeMap<String, String>,
    /// The backend's [`Backend::version`](backend::Backend::version) when the edits were read.
    pub version: Option<String>,
}

/// The outcome of [`Files::apply`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Applied {
    /// Every change landed.
    Committed {
        /// The paths that changed, sorted.
        paths: Vec<String>,
        /// The backend's revision.
        version: Option<String>,
    },
    /// Nothing changed.
    Conflict {
        /// The paths both sides changed differently, sorted. A conflict over the backend's
        /// revision lists none.
        paths: Vec<String>,
        /// The backend's revision.
        version: Option<String>,
    },
}

// One record in the form `changes` reads.
fn record(changes: &Changes) -> Value {
    let files: Vec<Value> = changes
        .files
        .iter()
        .map(|(name, data)| json!({ "path": name, "data": crate::base64(data) }))
        .collect();
    let links: Vec<Value> = changes
        .links
        .iter()
        .map(|(path, target)| json!({ "path": path, "target": target }))
        .collect();
    let modes: Vec<Value> = changes
        .modes
        .iter()
        .map(|(path, mode)| json!({ "path": path, "mode": mode }))
        .collect();
    let moved: Vec<Value> = changes
        .moved
        .iter()
        .map(|(to, from)| json!({ "from": from, "to": to }))
        .collect();
    json!({
        "files": files,
        "directories": changes.directories,
        "deleted": changes.deleted,
        "links": links,
        "modes": modes,
        "moved": moved,
        "version": changes.version,
    })
}

impl Files {
    pub(crate) const fn new(handle: Arc<Handle>) -> Self {
        Self { handle }
    }

    /// Claim the live mount at `mount` for this view, which fences every earlier claim. The
    /// view's grants on the mount point bound the claim.
    /// # Errors
    /// Fails with [`HostError::NotFound`] when `mount` names no live mount, with
    /// [`HostError::Denied`] when the view cannot read it, and with the worker's refusal.
    pub async fn claim(&self, mount: &str) -> Result<live::Session, HostError> {
        let handle = self.handle.live_claim(mount).await?;
        Ok(live::Session { handle })
    }

    /// Read back the edits to the read-only backend at `mount`, which the sandbox keeps in
    /// its private tree.
    /// # Errors
    /// Fails with [`HostError::NotFound`] when `mount` names no read-only mount, and with
    /// [`HostError::Denied`] without a read grant on it.
    pub async fn changes(&self, mount: &str) -> Result<Changes, HostError> {
        let reply = self.call("changes", &json!({ "path": mount })).await?;
        let list = |key: &str| -> Vec<String> {
            reply
                .get(key)
                .and_then(Value::as_array)
                .map(|items| {
                    items
                        .iter()
                        .filter_map(|item| item.as_str().map(str::to_owned))
                        .collect()
                })
                .unwrap_or_default()
        };
        let mut files = BTreeMap::new();
        for file in reply
            .get("files")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or_default()
        {
            let name = file.get("path").and_then(Value::as_str).unwrap_or_default();
            let data = file.get("data").and_then(Value::as_str).unwrap_or_default();
            files.insert(
                name.to_owned(),
                crate::unbase64(data).ok_or(HostError::Storage)?,
            );
        }
        let pairs = |key: &str, left: &str, right: &str| -> BTreeMap<String, String> {
            reply
                .get(key)
                .and_then(Value::as_array)
                .map(Vec::as_slice)
                .unwrap_or_default()
                .iter()
                .filter_map(|item| {
                    let a = item.get(left)?.as_str()?;
                    let b = item.get(right)?.as_str()?;
                    Some((a.to_owned(), b.to_owned()))
                })
                .collect()
        };
        let modes = reply
            .get("modes")
            .and_then(Value::as_array)
            .map(Vec::as_slice)
            .unwrap_or_default()
            .iter()
            .filter_map(|item| {
                let path = item.get("path")?.as_str()?;
                let mode = u32::try_from(item.get("mode")?.as_u64()?).ok()?;
                Some((path.to_owned(), mode))
            })
            .collect();
        Ok(Changes {
            deleted: list("deleted"),
            directories: list("directories"),
            files,
            links: pairs("links", "path", "target"),
            modes,
            moved: pairs("moved", "to", "from"),
            version: reply
                .get("version")
                .and_then(Value::as_str)
                .map(str::to_owned),
        })
    }

    /// Apply a Hand's `changes` to the read-only mount at `mount` against the `base` record it
    /// started from, all or none. A path the Hand left as the base showed keeps this sandbox's
    /// newer edit. A path both sides changed differently, or a backend revision that differs
    /// from either record's, returns [`Applied::Conflict`] and changes nothing. A store commits
    /// every change at once. The backend never changes.
    /// # Errors
    /// Fails with [`HostError::Denied`] without a write grant on the mount, and with
    /// [`HostError::InvalidPath`] for a path that is not absolute and canonical.
    pub async fn apply(
        &self,
        mount: &str,
        changes: &Changes,
        base: &Changes,
    ) -> Result<Applied, HostError> {
        let reply = self
            .call(
                "apply",
                &json!({ "path": mount, "changes": record(changes), "base": record(base) }),
            )
            .await?;
        let paths = reply
            .get("paths")
            .and_then(Value::as_array)
            .map(|items| {
                items
                    .iter()
                    .filter_map(|item| item.as_str().map(str::to_owned))
                    .collect()
            })
            .unwrap_or_default();
        let version = reply
            .get("version")
            .and_then(Value::as_str)
            .map(str::to_owned);
        Ok(match reply.get("status").and_then(Value::as_str) {
            Some("committed") => Applied::Committed { paths, version },
            _ => Applied::Conflict { paths, version },
        })
    }

    // Pins each GitHub repository, loads its file list and loads its preloaded files.
    pub(crate) async fn prepare(&self) -> Result<(), HostError> {
        self.call("prepare", &json!({})).await?;
        Ok(())
    }

    async fn call(&self, action: &str, input: &Value) -> Result<Value, HostError> {
        self.handle.fs(action, &input.to_string()).await
    }

    async fn stats(&self, action: &str, bytes: &[u8]) -> Result<Stat, HostError> {
        let stat = self.call(action, &json!({ "path": path(bytes) })).await?;
        // The volume's canonical name: the link itself for lstat, the target for stat.
        let canonical = if action == "lstat" {
            let (parent, name) = match bytes.iter().rposition(|&b| b == b'/') {
                Some(0) => (&b"/"[..], bytes.get(1..).unwrap_or_default()),
                Some(at) => (
                    bytes.get(..at).unwrap_or_default(),
                    bytes.get(at + 1..).unwrap_or_default(),
                ),
                None => (&b"."[..], bytes),
            };
            let mut base = self.realpath(parent).await?;
            if base.last() != Some(&b'/') {
                base.push(b'/');
            }
            base.extend_from_slice(name);
            base
        } else {
            self.realpath(bytes).await?
        };
        Ok(Stat {
            path: canonical,
            size: number(stat.get("size")),
            kind: FileType::parse(stat.get("type")),
            mode: number(stat.get("mode")),
            nlink: number(stat.get("nlink")),
            uid: number(stat.get("uid")),
            gid: number(stat.get("gid")),
            atime_ms: float(stat.get("atimeMs")),
            mtime_ms: float(stat.get("mtimeMs")),
            ctime_ms: float(stat.get("ctimeMs")),
            birthtime_ms: float(stat.get("birthtimeMs")),
        })
    }

    /// Inspect a file or directory without reading its contents, following every link.
    /// # Errors
    /// Rejects closed views, missing, invalid or denied paths, and a chain of more than 40
    /// links with [`HostError::Loop`].
    pub async fn stat(&self, path: &[u8]) -> Result<Stat, HostError> {
        self.stats("stat", path).await
    }

    /// Describe a final symbolic link itself instead of its target.
    /// # Errors
    /// Returns the same errors as [`Self::stat`].
    pub async fn lstat(&self, path: &[u8]) -> Result<Stat, HostError> {
        self.stats("lstat", path).await
    }

    /// Replace the permission bits, such as `0o755`, and keep the type bits.
    /// # Errors
    /// Rejects missing or denied paths, and a backend with [`HostError::Unsupported`].
    pub async fn chmod(&self, bytes: &[u8], mode: u32) -> Result<(), HostError> {
        self.call("chmod", &json!({ "path": path(bytes), "mode": mode }))
            .await
            .map(drop)
    }

    /// Store the owner and group. The volume enforces no ownership.
    /// # Errors
    /// Returns the same errors as [`Self::chmod`].
    pub async fn chown(&self, bytes: &[u8], uid: u32, gid: u32) -> Result<(), HostError> {
        self.call(
            "chown",
            &json!({ "path": path(bytes), "uid": uid, "gid": gid }),
        )
        .await
        .map(drop)
    }

    async fn times(
        &self,
        action: &str,
        bytes: &[u8],
        atime_ms: f64,
        mtime_ms: f64,
    ) -> Result<(), HostError> {
        if !atime_ms.is_finite()
            || !mtime_ms.is_finite()
            || atime_ms.abs() > 9.2e12
            || mtime_ms.abs() > 9.2e12
        {
            return Err(HostError::InvalidRange);
        }
        // Node's numeric times count seconds.
        let input =
            json!({ "path": path(bytes), "atime": atime_ms / 1000.0, "mtime": mtime_ms / 1000.0 });
        self.call(action, &input).await.map(drop)
    }

    /// Set the access and modification times in milliseconds since the Unix epoch.
    /// # Errors
    /// Returns the same errors as [`Self::chmod`], and rejects a time that is not finite or
    /// lies past the year 2262 with [`HostError::InvalidRange`].
    pub async fn utimes(&self, path: &[u8], atime_ms: f64, mtime_ms: f64) -> Result<(), HostError> {
        self.times("utimes", path, atime_ms, mtime_ms).await
    }

    /// Set the times of a final symbolic link itself, as Node's `lutimes` does.
    /// # Errors
    /// Returns the same errors as [`Self::utimes`].
    pub async fn lutimes(
        &self,
        path: &[u8],
        atime_ms: f64,
        mtime_ms: f64,
    ) -> Result<(), HostError> {
        self.times("lutimes", path, atime_ms, mtime_ms).await
    }

    /// Create a symbolic link at `path` that points to `target`, in Node's argument order.
    /// Resolution checks the grants of the target, never those of the link.
    /// # Errors
    /// Rejects an existing path, a missing parent and denied writes.
    pub async fn symlink(&self, target: &[u8], link: &[u8]) -> Result<(), HostError> {
        self.call(
            "symlink",
            &json!({ "target": path(target), "path": path(link) }),
        )
        .await
        .map(drop)
    }

    /// Return the target a symbolic link stores.
    /// # Errors
    /// Rejects missing or denied paths, and an entry that is not a link with
    /// [`HostError::InvalidPath`].
    pub async fn readlink(&self, bytes: &[u8]) -> Result<Vec<u8>, HostError> {
        Ok(self::bytes(Some(
            &self
                .call("readlink", &json!({ "path": path(bytes) }))
                .await?,
        )))
    }

    /// Add the name `dest` for the file at `path`. Both names share bytes and metadata.
    /// # Errors
    /// Rejects directories, an existing destination and denied paths.
    pub async fn link(&self, bytes: &[u8], dest: &[u8]) -> Result<(), HostError> {
        self.call("link", &json!({ "path": path(bytes), "dest": path(dest) }))
            .await
            .map(drop)
    }

    /// Check whether the view can inspect this path.
    /// # Errors
    /// Returns the same errors as [`Self::stat`].
    pub async fn access(&self, bytes: &[u8]) -> Result<(), HostError> {
        self.call("access", &json!({ "path": path(bytes) }))
            .await
            .map(drop)
    }

    /// Resolve an existing name to an absolute path.
    /// # Errors
    /// Returns the same errors as [`Self::stat`].
    pub async fn realpath(&self, bytes: &[u8]) -> Result<Vec<u8>, HostError> {
        Ok(self::bytes(Some(
            &self
                .call("realpath", &json!({ "path": path(bytes) }))
                .await?,
        )))
    }

    /// List sorted child basenames. A name that is not UTF-8 fails with
    /// [`HostError::InvalidText`].
    /// # Errors
    /// Rejects closed views and absent, non-directory or denied paths.
    pub async fn readdir(&self, bytes: &[u8]) -> Result<Vec<Vec<u8>>, HostError> {
        Ok(names(
            &self
                .call("readdir", &json!({ "path": path(bytes) }))
                .await?,
        ))
    }

    /// Inspect each child in directory order. A symbolic link reports itself.
    /// # Errors
    /// Returns listing errors or a lookup error if a child disappears.
    pub async fn readdir_with_file_types(&self, bytes: &[u8]) -> Result<Vec<Dirent>, HostError> {
        let list = self
            .call(
                "readdir",
                &json!({ "path": path(bytes), "withFileTypes": true }),
            )
            .await?;
        Ok(list
            .as_array()
            .map(|items| {
                items
                    .iter()
                    .map(|item| Dirent {
                        name: self::bytes(item.get("name")),
                        kind: FileType::parse(item.get("type")),
                    })
                    .collect()
            })
            .unwrap_or_default())
    }

    /// List relative names that match the volume pattern.
    /// # Errors
    /// Rejects closed views and invalid or denied patterns.
    pub async fn glob(&self, pattern: &[u8]) -> Result<Vec<Vec<u8>>, HostError> {
        Ok(names(
            &self.call("glob", &json!({ "path": path(pattern) })).await?,
        ))
    }

    /// Create a directory and optionally its missing parents.
    /// # Errors
    /// Rejects denied writes, unavailable parents and name collisions.
    pub async fn mkdir(&self, bytes: &[u8], recursive: bool) -> Result<(), HostError> {
        self.call(
            "mkdir",
            &json!({ "path": path(bytes), "recursive": recursive }),
        )
        .await
        .map(drop)
    }

    /// Create a unique directory and return its absolute name.
    /// # Errors
    /// Rejects denied writes, invalid prefixes and exhausted capacity.
    pub async fn mkdtemp(&self, prefix: &[u8]) -> Result<Vec<u8>, HostError> {
        Ok(self::bytes(Some(
            &self
                .call("mkdtemp", &json!({ "path": path(prefix) }))
                .await?,
        )))
    }

    /// Move an entry within the volume.
    /// # Errors
    /// Rejects denied paths, unavailable parents and incompatible destinations.
    pub async fn rename(&self, bytes: &[u8], dest: &[u8]) -> Result<(), HostError> {
        self.call(
            "rename",
            &json!({ "path": path(bytes), "dest": path(dest) }),
        )
        .await
        .map(drop)
    }

    /// Remove an entry. Force ignores a missing path.
    /// # Errors
    /// Rejects denied paths and directories without recursive removal.
    pub async fn rm(&self, bytes: &[u8], recursive: bool, force: bool) -> Result<(), HostError> {
        let input = json!({ "path": path(bytes), "recursive": recursive, "force": force });
        self.call("rm", &input).await.map(drop)
    }

    /// Remove a regular file.
    /// # Errors
    /// Rejects directories and missing or denied paths.
    pub async fn unlink(&self, bytes: &[u8]) -> Result<(), HostError> {
        self.call("unlink", &json!({ "path": path(bytes) }))
            .await
            .map(drop)
    }

    /// Remove an empty directory or its whole subtree.
    /// # Errors
    /// Rejects files, denied paths and nonempty directories without recursion.
    pub async fn rmdir(&self, bytes: &[u8], recursive: bool) -> Result<(), HostError> {
        self.call(
            "rmdir",
            &json!({ "path": path(bytes), "recursive": recursive }),
        )
        .await
        .map(drop)
    }

    /// Copy a file, optionally refusing an existing destination.
    /// # Errors
    /// Rejects directories, denied paths, missing sources and exclusive collisions.
    pub async fn copy_file(
        &self,
        bytes: &[u8],
        dest: &[u8],
        exclusive: bool,
    ) -> Result<(), HostError> {
        let input = json!({ "path": path(bytes), "dest": path(dest), "exclusive": exclusive });
        self.call("copyFile", &input).await.map(drop)
    }

    /// Copy a file or, with recursion, a directory. Force allows replacement.
    /// # Errors
    /// Rejects missing sources, denied paths and invalid destinations.
    pub async fn cp(
        &self,
        bytes: &[u8],
        dest: &[u8],
        recursive: bool,
        force: bool,
    ) -> Result<(), HostError> {
        let input = json!({
            "path": path(bytes), "dest": path(dest), "recursive": recursive, "force": force,
        });
        self.call("cp", &input).await.map(drop)
    }

    /// Resize a file, filling any extension with zero bytes.
    /// # Errors
    /// Rejects missing or denied files and exhausted capacity.
    pub async fn truncate(&self, bytes: &[u8], length: u32) -> Result<(), HostError> {
        self.call(
            "truncate",
            &json!({ "path": path(bytes), "length": length }),
        )
        .await
        .map(drop)
    }

    /// Copy up to `length` bytes at `offset`, or the whole file without a range.
    /// # Errors
    /// Rejects denied, closed or missing paths.
    pub async fn read_file(
        &self,
        bytes: &[u8],
        range: Option<(u64, u32)>,
    ) -> Result<Vec<u8>, HostError> {
        let mut input = json!({ "path": path(bytes) });
        if let Some((offset, length)) = range {
            crate::set(
                &mut input,
                "range",
                json!({ "offset": offset, "length": length }),
            );
        }
        self.handle
            .fs_bytes("readFile", &input.to_string(), &[])
            .await
    }

    /// Decode the whole file as Node does, replacing invalid UTF-8 with U+FFFD.
    /// # Errors
    /// Rejects inaccessible files. Use [`Self::read_text`] for strict UTF-8.
    pub async fn read_file_utf8(&self, bytes: &[u8]) -> Result<String, HostError> {
        let text = self
            .call(
                "readFile",
                &json!({ "path": path(bytes), "encoding": "utf8" }),
            )
            .await?;
        Ok(string(Some(&text)))
    }

    /// Read `(start_line, line_count)` or the entire file.
    /// # Errors
    /// Also rejects invalid UTF-8 and zero-based ranges.
    pub async fn read_text(
        &self,
        path: &str,
        lines: Option<(u32, u32)>,
    ) -> Result<Text, HostError> {
        let mut input = json!({ "path": path });
        if let Some((start, count)) = lines {
            crate::set(&mut input, "startLine", start);
            crate::set(&mut input, "lineCount", count);
        }
        let window = self.call("readText", &input).await?;
        Ok(Text {
            file: File::parse(window.get("file").unwrap_or(&Value::Null)),
            text: string(window.get("text")),
            start_line: number(window.get("startLine")),
            line_count: number(window.get("lineCount")),
            truncated: window
                .get("truncated")
                .and_then(Value::as_bool)
                .unwrap_or_default(),
        })
    }

    /// Append at EOF or create the file.
    /// # Errors
    /// Rejects closed or denied writes, absent parents and exhausted capacity.
    pub async fn append_file(&self, bytes: &[u8], data: &[u8]) -> Result<Commit, HostError> {
        let input = json!({ "path": path(bytes) });
        self.write("appendFile", &input, data).await
    }

    /// Create or unconditionally replace a file.
    /// # Errors
    /// Rejects invalid paths, missing replacement targets and capacity failures.
    pub async fn write_file(
        &self,
        bytes: &[u8],
        data: &[u8],
        mode: Mode,
    ) -> Result<Commit, HostError> {
        let mode = match mode {
            Mode::Create => "create",
            Mode::Replace => "replace",
            Mode::Upsert => "upsert",
        };
        let input = json!({ "path": path(bytes), "mode": mode });
        self.write("writeFile", &input, data).await
    }

    // The bytes cross the core raw, beside the JSON options.
    async fn write(&self, action: &str, input: &Value, data: &[u8]) -> Result<Commit, HostError> {
        let reply = self
            .handle
            .fs_bytes(action, &input.to_string(), data)
            .await?;
        Ok(Commit::parse(&crate::native::json(&reply)))
    }

    /// Create a new file or replace a whole observed file.
    /// # Errors
    /// Rejects partial references and denied writes.
    pub async fn write_text(&self, target: Target<'_>, text: &str) -> Result<Commit, HostError> {
        let input = match target {
            Target::Path(path) => json!({ "path": path, "text": text }),
            Target::File(file) => json!({ "file": file.json(), "text": text }),
        };
        Ok(Commit::parse(&self.call("writeText", &input).await?))
    }

    /// Replace a unique match or every non-overlapping match in a whole file.
    /// # Errors
    /// Rejects invalid ranges, denied writes and empty patterns.
    pub async fn edit(
        &self,
        file: &File,
        old_text: &str,
        new_text: &str,
        replace_all: bool,
    ) -> Result<Commit, HostError> {
        self.edit_with_request(file, old_text, new_text, replace_all, None)
            .await
    }

    /// Supply the identical observation and request on retry to recover the original result.
    /// # Errors
    /// A request requires a store and a contiguous sequence within its stream.
    pub async fn edit_with_request(
        &self,
        file: &File,
        old_text: &str,
        new_text: &str,
        replace_all: bool,
        retry: Option<EditRequest<'_>>,
    ) -> Result<Commit, HostError> {
        let mut input = json!({
            "file": file.json(), "oldText": old_text, "newText": new_text, "replaceAll": replace_all,
        });
        if let Some(request) = retry {
            crate::set(
                &mut input,
                "request",
                json!({ "stream": request.stream, "sequence": request.sequence }),
            );
        }
        Ok(Commit::parse(&self.call("edit", &input).await?))
    }
}
