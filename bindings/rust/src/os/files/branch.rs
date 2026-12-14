//! Private forks and frozen reviews under the publication rules of core/004-handoff.
use super::{Create, EditRequest, HostError, Request, Version};
use crate::os::{Limits, Os, View, fs};
use std::ops::Deref;
use std::sync::{Arc, Mutex, PoisonError};

/// A private filesystem owner. Its views cannot fork, publish or run host tools.
pub struct Branch {
    owner: Os,
    base: Version,
    snapshot: Mutex<Option<Vec<u8>>>,
}

/// A path and its byte images. An absent file differs from an empty file.
#[derive(Debug, PartialEq, Eq)]
pub struct Entry {
    /// Canonical absolute byte path.
    pub path: Vec<u8>,
    /// File at the fork point.
    pub before: Option<Vec<u8>>,
    /// File at review time.
    pub after: Option<Vec<u8>>,
}

/// A review survives branch edits and close. Only its original owner can publish it.
#[derive(Debug)]
pub struct Changes {
    /// Display copies. Editing these bytes never changes the publication.
    pub entries: Vec<Entry>,
    base: Version,
    record: Vec<u8>,
}

/// Publication of a complete review, including an empty one.
#[derive(Debug, PartialEq, Eq)]
pub enum Apply {
    /// Parent version after publication.
    Committed {
        /// An empty review preserves the parent version.
        version: Version,
    },
    /// Different owner or stale parent revision. No file changed.
    Conflict,
}

impl Os {
    /// Pin private files and ceilings without copying host registrations or live mounts.
    /// # Errors
    /// Rejects closed owners, insufficient file rights and snapshots over 16 MiB.
    pub fn fork(&self) -> Result<Branch, HostError> {
        let snapshot = self.fs.call(Request {
            op: 40,
            ..Request::default()
        })?;
        let mut owner = Self::create_lite(Create {
            programs: vec![fs()],
            limits: Limits {
                fuel: Some(self.js.grants.fuel),
                memory_bytes: Some(self.js.grants.memory),
                pipe_bytes: Some(self.js.grants.jobs.pipe),
                output_bytes: Some(self.js.grants.jobs.output),
                io_bytes: Some(u64::from(self.js.grants.jobs.io)),
                timer_ms: Some(self.js.grants.jobs.timer_ms),
                network_requests: Some(0),
            },
            ..Create::default()
        })?;
        owner.js.view.fs.access.clone_from(&self.fs.access);
        owner.js.view.js.access.clone_from(&self.fs.access);
        owner.fs.call(Request {
            op: 41,
            a: &snapshot.data,
            ..Request::default()
        })?;
        debug_assert_eq!(owner.capabilities().host_tools, Vec::<String>::new());
        debug_assert_eq!(owner.capabilities().languages, Vec::<String>::new());
        Ok(Branch {
            owner,
            base: Version {
                machine: Arc::downgrade(&self.fs.shared),
                incarnation: self.fs.incarnation,
                revision: snapshot.revision,
            },
            snapshot: Mutex::new(Some(snapshot.data)),
        })
    }

    /// Publish only the reviewed bytes if the parent still matches the fork point.
    /// # Errors
    /// Rejects closed owners, denied writes and capacity failures.
    pub fn apply(&self, changes: &Changes) -> Result<Apply, HostError> {
        self.apply_with_request(changes, None)
    }

    /// Retry the same frozen review and request after restore to recover the original result.
    /// # Errors
    /// A request requires a store and a contiguous sequence. Different inputs at the same
    /// sequence return [`HostError::Mismatch`].
    pub fn apply_with_request(
        &self,
        changes: &Changes,
        retry: Option<EditRequest<'_>>,
    ) -> Result<Apply, HostError> {
        self.fs.with_volume(|volume, access| {
            if !self.fs.owns(&changes.base) {
                // A foreign review must still observe a fenced owner.
                if self.fs.incarnation.is_some() {
                    volume.call(
                        access,
                        Request {
                            op: 44,
                            ..Request::default()
                        },
                    )?;
                }
                return Ok(Apply::Conflict);
            }
            let reply = volume.call(
                access,
                Request {
                    op: 43,
                    a: &changes.record,
                    retry,
                    ..Request::default()
                },
            )?;
            match reply.status {
                0 => Ok(Apply::Committed {
                    version: Version {
                        machine: Arc::downgrade(&self.fs.shared),
                        incarnation: self.fs.incarnation,
                        revision: reply.revision,
                    },
                }),
                1 => Ok(Apply::Conflict),
                _ => Err(HostError::Unsupported),
            }
        })
    }
}

impl Deref for Branch {
    type Target = View;
    fn deref(&self) -> &View {
        &self.owner
    }
}

impl Branch {
    /// Freeze the changes since the fork, not since the previous review.
    /// # Errors
    /// Rejects closed branches, denied reads and records over 16 MiB.
    pub fn diff(&self) -> Result<Changes, HostError> {
        let snapshot = self.snapshot.lock().unwrap_or_else(PoisonError::into_inner);
        let record = self
            .fs
            .call(Request {
                op: 42,
                a: snapshot.as_deref().ok_or(HostError::Closed)?,
                ..Request::default()
            })?
            .data;
        drop(snapshot);
        let mut bytes = record.as_slice();
        if word(&mut bytes)? != self.base.revision {
            return Err(HostError::Unsupported);
        }
        let mut entries = Vec::new();
        for _ in 0..word(&mut bytes)? {
            entries.push(Entry {
                path: field(&mut bytes)?.ok_or(HostError::InvalidPath)?,
                before: field(&mut bytes)?,
                after: field(&mut bytes)?,
            });
        }
        if !bytes.is_empty() {
            return Err(HostError::Unsupported);
        }
        Ok(Changes {
            entries,
            base: self.base.clone(),
            record,
        })
    }

    /// Release the snapshot and private volume and invalidate all branch views.
    pub fn close(&self) {
        self.owner.close();
        self.snapshot
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
    }
}

fn word(bytes: &mut &[u8]) -> Result<u32, HostError> {
    let (head, tail) = bytes.split_first_chunk().ok_or(HostError::Unsupported)?;
    *bytes = tail;
    Ok(u32::from_le_bytes(*head))
}

fn field(bytes: &mut &[u8]) -> Result<Option<Vec<u8>>, HostError> {
    let size = word(bytes)?;
    if size == u32::MAX {
        return Ok(None);
    }
    let (head, tail) = bytes
        .split_at_checked(size as usize)
        .ok_or(HostError::Unsupported)?;
    *bytes = tail;
    Ok(Some(head.to_vec()))
}
