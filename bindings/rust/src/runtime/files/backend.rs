//! Host storage that replaces the private tree or serves one mount beside it. Paths are
//! absolute and relative to the root (`/work` by default) or the mount point, so `/work/src/a`
//! arrives as `/src/a` and the root as `/`. A backend answers through its methods at once, or
//! overrides [`Backend::call`] to answer a request later with a future. The runtime awaits the
//! future and keeps its answer in the core, so each request reaches the backend once.

use std::{future::Future, pin::Pin};

/// A backend's refusal. Every other failure maps to [`Failure::Storage`].
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Failure {
    /// The path or its parent does not exist.
    NotFound,
    /// A file or directory already holds the path.
    Exists,
    /// A parent is a file.
    NotDirectory,
    /// The path names a directory where a file was required.
    IsDirectory,
    /// Remove or rename met a directory that has entries.
    NotEmpty,
    /// The storage refused the operation.
    Denied,
    /// The storage failed.
    Storage,
    /// The target lies on other storage.
    CrossDevice,
    /// The path is in use and cannot move or go.
    Busy,
    /// The storage cannot hold the name, such as one with a backslash.
    InvalidPath,
}

/// What a path names.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Kind {
    /// A regular file.
    #[default]
    File,
    /// A directory.
    Directory,
    /// A symbolic link. [`Backend::read`] returns its target.
    Symlink,
}

/// One directory entry. Order does not matter, since the volume sorts entries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    /// Name without a slash.
    pub name: String,
    /// What the entry names.
    pub kind: Kind,
}

/// What a path names and its size in bytes. Directories report zero, and a link counts its
/// target's bytes. A field left `None` reads as the default: permission bits `0o644` for a
/// file, `0o755` for a directory and `0o777` for a link, and the runtime clock.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Stat {
    /// What the path names.
    pub kind: Kind,
    /// File size in bytes.
    pub size: u64,
    /// The permission bits, such as `0o755`.
    pub mode: Option<u32>,
    /// The modification time.
    pub modified: Option<std::time::SystemTime>,
}

/// One request the runtime makes of a backend.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Request {
    /// [`Backend::read`].
    Read(String),
    /// [`Backend::write`].
    Write(String, Vec<u8>),
    /// [`Backend::list`].
    List(String),
    /// [`Backend::stat`].
    Stat(String),
    /// [`Backend::mkdir`].
    Mkdir(String),
    /// [`Backend::remove`].
    Remove(String),
    /// [`Backend::rename`], from the first path to the second.
    Rename(String, String),
    /// [`Backend::version`].
    Version,
    /// One GET for a [`Backend::repository`]: the URL and its headers, in order.
    Fetch(String, Vec<(String, String)>),
}

/// A backend's answer to one [`Request`], of the kind the request names.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reply {
    /// A file's bytes, for [`Request::Read`].
    Data(Vec<u8>),
    /// A directory's entries, for [`Request::List`].
    Entries(Vec<Entry>),
    /// A path's description, for [`Request::Stat`].
    Stat(Stat),
    /// The revision, for [`Request::Version`].
    Version(Option<String>),
    /// A change took effect.
    Done,
    /// The HTTP status and body, for [`Request::Fetch`].
    Response(u16, Vec<u8>),
}

/// A GitHub repository at one ref, which the runtime serves itself. It pins the ref's commit
/// and loads the file list when an async create prepares it, then loads each file on its
/// first read and checks it against its blob SHA.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Repository {
    /// The account or organization.
    pub owner: String,
    /// The repository's name.
    pub repo: String,
    /// A branch, tag or commit. Empty names `HEAD`.
    pub reference: String,
    /// A token sent as `Authorization: Bearer`.
    pub token: Option<String>,
    /// Globs relative to the repository root whose files load while the runtime prepares.
    pub preload: Vec<String>,
    /// The newest commits a read-only `.git` serves to `git`, at most 1000. Zero serves none.
    /// An async create lists them with one request per 100, and older trees and files load on
    /// first use. Preparing fails with `Storage` for a file list that GitHub truncates.
    pub history: u32,
}

/// A future that answers one request.
pub type Later = Pin<Box<dyn Future<Output = Result<Reply, Failure>> + Send>>;

/// How a backend answers a request: at once, or later through a future.
pub enum Answer {
    /// The answer, at once.
    Now(Result<Reply, Failure>),
    /// The answer, once the future completes. The runtime polls it.
    Later(Later),
}

/// Storage for every file call of one runtime. Implement [`Backend::read`], [`Backend::list`]
/// and [`Backend::stat`] to answer at once, or [`Backend::call`] to answer any request later.
pub trait Backend: Send + Sync {
    /// Return a file's bytes.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn read(&self, path: &str) -> Result<Vec<u8>, Failure> {
        let _ = path;
        Err(Failure::Storage)
    }
    /// Create or replace a file. The parent exists.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn write(&self, path: &str, data: &[u8]) -> Result<(), Failure> {
        let _ = (path, data);
        Err(Failure::Denied)
    }
    /// List a directory.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn list(&self, path: &str) -> Result<Vec<Entry>, Failure> {
        let _ = path;
        Err(Failure::Storage)
    }
    /// Describe a path, or fail with [`Failure::NotFound`].
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn stat(&self, path: &str) -> Result<Stat, Failure> {
        let _ = path;
        Err(Failure::Storage)
    }
    /// Create one directory. The parent exists.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn mkdir(&self, path: &str) -> Result<(), Failure> {
        let _ = path;
        Err(Failure::Denied)
    }
    /// Remove a file or an empty directory.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn remove(&self, path: &str) -> Result<(), Failure> {
        let _ = path;
        Err(Failure::Denied)
    }
    /// Move a path, replacing a file or an empty directory at the target.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn rename(&self, source: &str, target: &str) -> Result<(), Failure> {
        let _ = (source, target);
        Err(Failure::Denied)
    }
    /// Whether the backend is read-only. The runtime then keeps every edit in its private
    /// tree, never calls `write`, `mkdir`, `remove` or `rename`, and reports the edits through
    /// `Files::changes`. A backend that leaves out the change calls returns `true`.
    fn read_only(&self) -> bool {
        false
    }
    /// The revision the backend serves, such as a commit. `Files::changes` reports it.
    fn version(&self) -> Option<String> {
        None
    }
    /// A GitHub repository the runtime serves itself. The runtime then sends this backend
    /// only [`Request::Fetch`] and keeps the backend read-only.
    fn repository(&self) -> Option<Repository> {
        None
    }
    /// A live mount, as [`crate::backends::live`] returns. The runtime then calls none of the
    /// methods above and reaches its worker only for a claim.
    fn live(&self) -> Option<&super::live::Live> {
        None
    }
    /// Answer one change, a [`Request::Write`], [`Request::Mkdir`], [`Request::Remove`] or
    /// [`Request::Rename`], with the operation ID of the guest call that makes it: `turn-7/2`
    /// for a `tools.fs` call, or the cell's scope, `#` and the change's number for a Node file
    /// call, such as `turn-7#3`. A replay, a restore and a takeover send a change again under
    /// the same ID, and one call changes each path once, so a backend that keys a receipt on the
    /// ID and the path applies each change once. The ID is empty outside a journaled call, such
    /// as a host's own [`crate::runtime::Files`] call. The default ignores it and answers
    /// through [`Backend::call`].
    fn change(&self, request: &Request, operation: &str) -> Answer {
        let _ = operation;
        self.call(request)
    }
    /// Answer one request. The default answers at once through the methods above. Return
    /// [`Answer::Later`] to answer from storage that needs a wait, such as a network call. A
    /// synchronous guest call on a request still waiting stops the cell at the call on an
    /// `fs.load` wait, which `exec` and `next()` settle once the answer lands.
    fn call(&self, request: &Request) -> Answer {
        Answer::Now(match request {
            Request::Read(path) => self.read(path).map(Reply::Data),
            Request::Write(path, data) => self.write(path, data).map(|()| Reply::Done),
            Request::List(path) => self.list(path).map(Reply::Entries),
            Request::Stat(path) => self.stat(path).map(Reply::Stat),
            Request::Mkdir(path) => self.mkdir(path).map(|()| Reply::Done),
            Request::Remove(path) => self.remove(path).map(|()| Reply::Done),
            Request::Rename(source, target) => self.rename(source, target).map(|()| Reply::Done),
            Request::Version => Ok(Reply::Version(self.version())),
            Request::Fetch(..) => Err(Failure::Storage),
        })
    }
}
