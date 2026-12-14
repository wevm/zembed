//! Advance a portable shell checkpoint without dispatch before publication.
use super::{HostError, Output, Shell, mount};
use crate::{native, recovery};
use serde::{Deserialize, Serialize};
use std::fmt;

/// Failure to advance or publish one shell checkpoint.
#[derive(Debug, PartialEq, Eq)]
pub enum AdvanceError {
    /// The shell or workspace rejected the step.
    Host(HostError),
    /// The store failed to load or publish the head.
    Store(recovery::Error),
    /// Invalid input, checkpoint or bridge response.
    Invalid,
    /// Another caller published first, or the store replayed an earlier commit.
    Conflict,
    /// The store cannot confirm publication. Do not retry the commit.
    Uncertain,
}

impl fmt::Display for AdvanceError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{self:?}")
    }
}

impl std::error::Error for AdvanceError {}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Input<'a> {
    job: &'a str,
    source: &'a str,
    programs: Vec<&'a str>,
    cwd: &'a str,
    read: &'a str,
    write: &'a str,
    fuel: u64,
    memory: u32,
    pipe_bytes: u32,
    tenant: &'a str,
    provider: &'a str,
    workspace: &'a str,
    incarnation: &'a str,
    rights: u8,
    max_bytes: u32,
    missing: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    reply: Option<Vec<u8>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    revision: Option<u32>,
}

#[derive(Deserialize)]
#[serde(
    remote = "mount::Request",
    rename_all = "camelCase",
    deny_unknown_fields
)]
struct Effect {
    op: mount::Op,
    id: String,
    path: String,
    bytes: Vec<u8>,
    expected_revision: Option<u32>,
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Step {
    Pending {
        #[serde(with = "Effect")]
        effect: mount::Request,
        #[serde(default)]
        lookup: bool,
    },
    Done {
        result: Output,
    },
    Progress {},
}

impl Input<'_> {
    fn step(&self, head: &[u8]) -> Result<Vec<u8>, AdvanceError> {
        let mut frame = vec![0; 4];
        serde_json::to_writer(&mut frame, self).map_err(|_| AdvanceError::Invalid)?;
        // Match the bridge's frame ceiling before copying an opaque store value.
        if frame.len().saturating_add(head.len()) > 6 << 20 {
            return Err(AdvanceError::Invalid);
        }
        let len =
            u32::try_from(frame.len() - 4).map_err(|_| AdvanceError::Host(HostError::Limit))?;
        let (prefix, _) = frame.split_at_mut(4);
        prefix.copy_from_slice(&len.to_le_bytes());
        frame.extend_from_slice(head);
        native::shell_step(&frame)
    }
}

fn decode(frame: &[u8]) -> Result<(Step, &[u8]), AdvanceError> {
    let (prefix, rest) = frame
        .split_first_chunk::<4>()
        .ok_or(AdvanceError::Invalid)?;
    let (json, head) = rest
        .split_at_checked(u32::from_le_bytes(*prefix) as usize)
        .ok_or(AdvanceError::Invalid)?;
    let step = serde_json::from_slice(json).map_err(|_| AdvanceError::Invalid)?;
    Ok((step, head))
}

impl Shell {
    fn input<'a>(&'a self, job: &'a str, source: &'a str) -> Result<Input<'a>, HostError> {
        if self.shared.lock().closed {
            return Err(HostError::Closed);
        }
        if !self.grants.allows("sh") || !self.grants.files {
            return Err(HostError::Denied);
        }
        let names = self
            .grants
            .shell_programs
            .as_deref()
            .ok_or(HostError::Denied)?;
        let access = self.access.as_deref().ok_or(HostError::Denied)?;
        let mount = self.mount.as_deref().ok_or(HostError::Denied)?;
        if !mount.grants.read {
            return Err(HostError::Denied);
        }
        if source.len() > 64 << 10 {
            return Err(HostError::Limit);
        }
        // Scope retains only shell utilities and sh. File access travels separately.
        let mut programs: Vec<_> = names.iter().map(String::as_str).collect();
        programs.extend(["fs", "sh"]);
        programs.sort_unstable();
        programs.dedup();
        Ok(Input {
            job,
            source,
            programs,
            cwd: &access.cwd,
            read: &access.read,
            write: &access.write,
            fuel: self.grants.fuel,
            memory: self.grants.memory,
            pipe_bytes: self.grants.jobs.pipe,
            tenant: &mount.binding.tenant,
            provider: &mount.binding.provider,
            workspace: &mount.binding.workspace,
            incarnation: &mount.binding.incarnation,
            rights: 1 | (u8::from(mount.grants.write) << 1),
            max_bytes: mount.grants.max_bytes,
            missing: false,
            reply: None,
            revision: None,
        })
    }

    /// Publish one step under `job`. Call again with the same source after `None`.
    /// Only an effect in a previously published head can claim the live workspace.
    /// A terminal head returns its retained output without a new publication.
    ///
    /// # Errors
    /// Requires explicit program scope, `fs`, `sh` and a readable mount. Propagates
    /// bridge, worker and store failures without retrying an effect or a publication.
    pub fn advance(
        &self,
        job: &str,
        source: &str,
        store: &dyn recovery::Store,
    ) -> Result<Option<Output>, AdvanceError> {
        let mut input = self.input(job, source).map_err(AdvanceError::Host)?;
        let loaded = store.load(job).map_err(AdvanceError::Store)?;
        let (expected, head) = match &loaded {
            Some(head) if head.bytes.is_empty() => return Err(AdvanceError::Invalid),
            Some(head) => (Some(head.token), head.bytes.as_slice()),
            None => (None, &[][..]),
        };
        let mut frame = input.step(head)?;
        let (mut step, mut next) = decode(&frame)?;
        if let Step::Pending { effect, lookup } = step {
            if head.is_empty() || !next.is_empty() {
                return Err(AdvanceError::Invalid);
            }
            drop(frame);
            let session = mount::Session::claim(self.mount.as_deref(), &self.shared)
                .map_err(|err| AdvanceError::Host(HostError::Mount(err)))?;
            match session.execute(&effect) {
                Ok(reply) => {
                    input.reply = Some(reply.bytes);
                    input.revision = Some(reply.revision);
                }
                Err(mount::Error::NotFound) if lookup => input.missing = true,
                Err(err) => return Err(AdvanceError::Host(HostError::Mount(err))),
            }
            frame = input.step(head)?;
            (step, next) = decode(&frame)?;
        }
        let output = match step {
            Step::Done { result } if next.is_empty() && !head.is_empty() => {
                return Ok(Some(result));
            }
            Step::Done { result } => Some(result),
            Step::Progress {} => None,
            Step::Pending { .. } => return Err(AdvanceError::Invalid),
        };
        if next.is_empty() {
            return Err(AdvanceError::Invalid);
        }
        match store
            .compare_exchange(job, expected, next)
            .map_err(AdvanceError::Store)?
        {
            recovery::Exchange::Stored(token) if Some(token) != expected => Ok(output),
            recovery::Exchange::Stored(_) => Err(AdvanceError::Store(recovery::Error::Storage)),
            recovery::Exchange::Uncertain => Err(AdvanceError::Uncertain),
            recovery::Exchange::Conflict | recovery::Exchange::Replayed => {
                Err(AdvanceError::Conflict)
            }
        }
    }
}
