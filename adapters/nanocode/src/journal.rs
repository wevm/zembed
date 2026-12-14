//! One private, local journal per binding. Hold the directory lock through dispatch and sync.
//! Nanocode's cell journal publishes pages in memory, not durable file-effect receipts.

mod gates;

use nanocode_gatelog::{GateStore, Session};
use nanocode_workspace_fs::Digest;
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::{self, BufRead, Read, Seek, Write};
use std::path::Path;
use zembed::os::mount::{Binding, Error, Grants, Reply, Request};

use crate::unavailable;

#[derive(Serialize, Deserialize)]
struct Claim {
    identity: [String; 4],
    epoch: u32,
    write: bool,
    #[serde(default)]
    remove: bool,
    #[serde(default)]
    list: bool,
    limit: u32,
    remaining: u64,
    inflight: Option<String>,
    gates: Option<gates::Position>,
}

fn identity(binding: &Binding) -> [String; 4] {
    [
        binding.tenant.clone(),
        binding.provider.clone(),
        binding.workspace.clone(),
        binding.incarnation.clone(),
    ]
}

pub(super) fn provision(
    dir: &Path,
    binding: &Binding,
    budget: u64,
    store: Option<&dyn GateStore>,
) -> io::Result<()> {
    let lock = File::open(dir)?;
    lock.lock()?;
    if fs::read_dir(dir)?.next().transpose()?.is_some() {
        return Err(io::ErrorKind::AlreadyExists.into());
    }
    let identity = identity(binding);
    let gates = store
        .map(|store| gates::Position::provision(store, &identity))
        .transpose()?;
    let claim = Claim {
        identity,
        epoch: 0,
        write: false,
        remove: false,
        list: false,
        limit: 0,
        remaining: budget,
        inflight: None,
        gates,
    };
    let file = File::create_new(dir.join("claim"))?;
    serde_json::to_writer(&file, &claim)?;
    file.sync_all()?;
    lock.sync_all()
}

#[derive(Serialize, Deserialize)]
#[serde(remote = "Error")]
enum Code {
    Binding,
    Closed,
    Denied,
    Invalid,
    Limit,
    Unsupported,
    Conflict,
    Fenced,
    Uncertain,
    NotFound,
    Unavailable,
}

#[derive(Serialize, Deserialize)]
enum Outcome {
    Reply { bytes: Vec<u8>, revision: u32 },
    Failed(#[serde(with = "Code")] Error),
}

pub(super) struct Locked<'a> {
    dir: &'a Path,
    lock: File,
    claim: Claim,
    gates: Option<(&'a dyn GateStore, &'a Session)>,
}

impl<'a> Locked<'a> {
    pub(super) fn open(workspace: &'a crate::Workspace) -> Result<Self, Error> {
        let dir = &workspace.journal;
        let lock = File::open(dir).map_err(unavailable)?;
        lock.lock().map_err(unavailable)?;
        let file = File::open(dir.join("claim")).map_err(unavailable)?;
        let size = file.metadata().map_err(unavailable)?.len();
        let mut reader = io::BufReader::new(file);
        let bytes = reader.fill_buf().map_err(unavailable)?;
        // The locked file is immutable. Stream long identities and short reads from byte zero.
        let claim: Claim = if bytes.len() as u64 == size {
            serde_json::from_slice(bytes)
        } else {
            serde_json::from_reader(reader)
        }
        .map_err(unavailable)?;
        if claim.identity != identity(&workspace.binding) {
            return Err(Error::Binding);
        }
        let gates = match (&claim.gates, workspace.gates.as_deref()) {
            (Some(position), Some(store)) => {
                // Only the session name and its hash are stable. Never cache the gate head.
                let session = workspace
                    .session
                    .get_or_init(|| Session::new(&position.session));
                position.check(store, session, &claim)?;
                Some((store, session))
            }
            (None, None) => None,
            _ => return Err(Error::Binding),
        };
        Ok(Self {
            dir,
            lock,
            claim,
            gates,
        })
    }

    fn publish(&self, name: &str, bytes: &[u8]) -> io::Result<()> {
        let temp = self.dir.join("pending");
        let mut file = File::create(&temp)?;
        file.write_all(bytes)?;
        file.sync_all()?;
        fs::rename(temp, self.dir.join(name))?;
        self.lock.sync_all()
    }

    pub(super) fn runtime(&mut self, cached: Option<u32>) -> Result<u32, Error> {
        if self.claim.inflight.is_some() {
            return Err(Error::Uncertain);
        }
        if cached != Some(self.claim.epoch) {
            // A zero limit belongs to the host. No mount can claim or use this epoch.
            self.advance(Grants::new(0))?;
        }
        Ok(self.claim.epoch)
    }

    pub(super) fn claim(mut self, grants: Grants) -> Result<u32, Error> {
        self.advance(grants)
    }

    fn advance(&mut self, grants: Grants) -> Result<u32, Error> {
        self.claim.epoch = self.claim.epoch.checked_add(1).ok_or(Error::Limit)?;
        self.claim.write = grants.write;
        self.claim.remove = grants.remove;
        self.claim.list = grants.list;
        self.claim.limit = grants.max_bytes;
        self.persist()?;
        Ok(self.claim.epoch)
    }

    fn persist(&self) -> Result<(), Error> {
        self.publish(
            "claim",
            &serde_json::to_vec(&self.claim).map_err(unavailable)?,
        )
        .map_err(unavailable)
    }

    pub(super) fn grants(&self, epoch: u32) -> Result<Grants, Error> {
        if epoch == 0 || epoch != self.claim.epoch || self.claim.limit == 0 {
            return Err(Error::Fenced);
        }
        Ok(Grants {
            read: true,
            write: self.claim.write,
            remove: self.claim.remove,
            list: self.claim.list,
            max_bytes: self.claim.limit,
        })
    }

    pub(super) fn run(
        mut self,
        request: &Request,
        limit: u32,
        dispatch: impl FnOnce(&Self) -> Result<Reply, Error>,
    ) -> Result<Reply, Error> {
        if let Some(gates) = self.gates {
            return self.run_gated(gates, request, limit, dispatch);
        }
        let key = Digest::of(request.id.as_bytes()).hex();
        let receipt = format!("{key}.result");
        let mut input = serde_json::to_vec(&(
            &request.id,
            &request.path,
            request.op as u32,
            request.expected_revision,
        ))
        .map_err(unavailable)?;
        input.extend_from_slice(&request.bytes);
        // Account for both directory entries and round up each payload by one filesystem block.
        let cost = input.len() as u64 + 2 * 4096;
        match fs::read(self.dir.join(&key)) {
            Ok(saved) if saved != input => return Err(Error::Conflict),
            Ok(_) => return self.replay(&key, cost, limit),
            Err(e) if e.kind() == io::ErrorKind::NotFound => (),
            Err(_) => return Err(Error::Unavailable),
        }
        if self.dir.join(&receipt).try_exists().map_err(unavailable)? {
            return Err(Error::Uncertain);
        }
        if self.claim.inflight.is_some() {
            return Err(Error::Uncertain);
        }
        // A JSON byte occupies at most three digits and a comma. The envelope fits in 64 bytes.
        let reserve = 4 * u64::from(limit) + 64;
        if cost + reserve > self.claim.remaining {
            return Err(Error::Limit);
        }
        let mut slot = File::create(self.dir.join("reserved")).map_err(unavailable)?;
        io::copy(&mut io::repeat(0).take(reserve), &mut slot).map_err(unavailable)?;
        slot.sync_all().map_err(unavailable)?;
        self.claim.inflight = Some(key.clone());
        self.persist()?;
        self.publish(&key, &input).map_err(unavailable)?;
        let outcome = match dispatch(&self) {
            Ok(Reply { bytes, revision }) => Outcome::Reply { bytes, revision },
            Err(Error::Uncertain) => return Err(Error::Uncertain),
            Err(Error::Limit) => {
                self.withdraw(&key).map_err(uncertain)?;
                return Err(Error::Limit);
            }
            Err(error) => Outcome::Failed(error),
        };
        let encoded = serde_json::to_vec(&outcome).map_err(uncertain)?;
        debug_assert!(encoded.len() as u64 <= reserve);
        self.finish(slot, &receipt, &encoded).map_err(uncertain)?;
        self.confirm(cost + encoded.len() as u64)?;
        outcome.deliver(limit)
    }

    fn confirm(&mut self, cost: u64) -> Result<(), Error> {
        self.claim.remaining = self
            .claim
            .remaining
            .checked_sub(cost)
            .ok_or(Error::Uncertain)?;
        self.claim.inflight = None;
        self.persist().map_err(uncertain)
    }

    fn withdraw(&mut self, key: &str) -> Result<(), Error> {
        fs::remove_file(self.dir.join(key)).map_err(unavailable)?;
        fs::remove_file(self.dir.join("reserved")).map_err(unavailable)?;
        self.lock.sync_all().map_err(unavailable)?;
        self.claim.inflight = None;
        self.persist()
    }

    fn finish(&self, mut slot: File, name: &str, bytes: &[u8]) -> io::Result<()> {
        slot.rewind()?;
        slot.write_all(bytes)?;
        slot.set_len(bytes.len() as u64)?;
        slot.sync_all()?;
        fs::rename(self.dir.join("reserved"), self.dir.join(name))?;
        self.lock.sync_all()
    }

    fn replay(&mut self, key: &str, cost: u64, limit: u32) -> Result<Reply, Error> {
        let Ok(bytes) = fs::read(self.dir.join(format!("{key}.result"))) else {
            return Err(Error::Uncertain);
        };
        let Ok(outcome) = serde_json::from_slice::<Outcome>(&bytes) else {
            return Err(Error::Uncertain);
        };
        // The receipt can survive a crash before the final claim rename.
        if self.claim.inflight.as_deref() == Some(key) {
            self.confirm(cost + bytes.len() as u64)?;
        }
        outcome.deliver(limit)
    }
}

fn uncertain<E>(_: E) -> Error {
    Error::Uncertain
}

impl Outcome {
    fn deliver(self, limit: u32) -> Result<Reply, Error> {
        match self {
            Self::Reply { bytes, .. } if bytes.len() > limit as usize => Err(Error::Limit),
            Self::Reply { bytes, revision } => Ok(Reply { bytes, revision }),
            Self::Failed(error) => Err(error),
        }
    }
}
