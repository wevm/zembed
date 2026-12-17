//! Ready-made storage for an fs tool's `backend` or `mounts`, and live mounts.

use std::sync::Arc;

use crate::sandbox::files::backend::{Answer, Backend, Failure, Repository, Request};
use crate::sandbox::files::live::{Binding, Live, Worker};

/// Performs one GET: the URL and its headers in order. Return [`Answer::Later`] to answer from
/// an async HTTP client.
pub type Fetch = dyn Fn(&str, &[(String, String)]) -> Answer + Send + Sync;

/// A GitHub repository that the sandbox serves itself, read-only. An async create pins the
/// ref's commit and loads the file list with one recursive Git Trees call, then each file
/// loads on its first read from the pinned commit, checked against its blob SHA. `fetch`
/// sends each request and answers with [`crate::sandbox::files::backend::Reply::Response`].
#[derive(Clone)]
pub struct GitHub {
    repository: Repository,
    fetch: Arc<Fetch>,
}

/// A GitHub repository for `fs`, fetched through `fetch`. Create refuses an empty owner or
/// repo with [`crate::sandbox::HostError::Unsupported`].
pub fn github(
    repository: Repository,
    fetch: impl Fn(&str, &[(String, String)]) -> Answer + Send + Sync + 'static,
) -> GitHub {
    GitHub {
        repository,
        fetch: Arc::new(fetch),
    }
}

impl Backend for GitHub {
    fn read_only(&self) -> bool {
        true
    }

    fn repository(&self) -> Option<Repository> {
        Some(self.repository.clone())
    }

    fn call(&self, request: &Request) -> Answer {
        match request {
            Request::Fetch(url, headers) => (self.fetch)(url, headers),
            _ => Answer::Now(Err(Failure::Storage)),
        }
    }
}

/// A live mount over `worker`, which must report `binding`. Each request body and reply holds
/// at most `max_bytes`. Create refuses a cap of zero or above 16 MiB with
/// [`crate::sandbox::HostError::Limit`], and an empty binding part with
/// [`crate::sandbox::HostError::Unsupported`].
pub fn live(binding: Binding, max_bytes: u32, worker: impl Worker + 'static) -> Live {
    Live {
        binding,
        max_bytes,
        worker: Arc::new(worker),
    }
}
