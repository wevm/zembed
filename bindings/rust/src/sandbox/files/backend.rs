//! Host storage that replaces the private tree or serves one mount beside it. Paths are
//! absolute and relative to the root (`/work` by default) or the mount point, so `/work/src/a`
//! arrives as `/src/a` and the root as `/`. Calls are synchronous.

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
}

/// What a path names.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    /// A regular file.
    File,
    /// A directory.
    Directory,
}

/// One directory entry. Order does not matter, since the volume sorts entries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Entry {
    /// Name without a slash.
    pub name: String,
    /// What the entry names.
    pub kind: Kind,
}

/// What a path names and its size in bytes. Directories report zero.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stat {
    /// What the path names.
    pub kind: Kind,
    /// File size in bytes.
    pub size: u64,
}

/// Storage for every file call of one sandbox. A backend excludes a store, so edits
/// keep no receipts and a restart reads whatever the storage holds.
pub trait Backend: Send + Sync {
    /// Return a file's bytes.
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn read(&self, path: &str) -> Result<Vec<u8>, Failure>;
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
    fn list(&self, path: &str) -> Result<Vec<Entry>, Failure>;
    /// Describe a path, or fail with [`Failure::NotFound`].
    ///
    /// # Errors
    ///
    /// Returns the storage's refusal as a [`Failure`].
    fn stat(&self, path: &str) -> Result<Stat, Failure>;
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
    /// Whether the backend is read-only. The sandbox then keeps every edit in its private
    /// tree, never calls `write`, `mkdir`, `remove` or `rename`, and reports the edits through
    /// `Files::changes`. A backend that leaves out the change calls returns `true`.
    fn read_only(&self) -> bool {
        false
    }
    /// The revision the backend serves, such as a commit. `Files::changes` reports it.
    fn version(&self) -> Option<String> {
        None
    }
}
