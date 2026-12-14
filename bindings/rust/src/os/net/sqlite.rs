//! Durable claims follow Network.tla N1 through N5. Only a committed insert permits a send.
mod native;

use super::{Claim, Effect, Error, Reply, hex};
use native::{Db, Param::Blob, Param::Int};
use serde::{Deserialize, Serialize};
use std::{ffi::CString, path::Path, sync::Mutex};

/// Durable network allowance and hop outcomes for one owner in a trusted SQLite file.
/// Delegate `Host::claim` and `Host::finish` here. The SDK also enforces the local ceiling.
/// No transaction or lock spans a transport call.
pub struct SqliteJournal {
    db: Mutex<Db>,
    owner: String,
}

impl SqliteJournal {
    /// Provision a new owner with a fixed lifetime ceiling, creating the file if needed.
    ///
    /// # Errors
    /// Returns conflict for an existing owner, invalid for a bad path or owner, or uncertain
    /// if SQLite cannot commit the new owner.
    pub fn create(path: impl AsRef<Path>, owner: &str, ceiling: u32) -> Result<Self, Error> {
        let mut db = connect(path.as_ref(), owner, true)?;
        db.transaction(|db| {
            db.execute(
                c"CREATE TABLE IF NOT EXISTS zembed_net_owners(
                    owner BLOB PRIMARY KEY, ceiling INTEGER NOT NULL, used INTEGER NOT NULL
                  ) WITHOUT ROWID",
                &[],
            )?;
            db.execute(
                c"CREATE TABLE IF NOT EXISTS zembed_net_hops(
                    owner BLOB, id BLOB, hop INTEGER, binding BLOB NOT NULL, plan BLOB NOT NULL,
                    outcome BLOB, PRIMARY KEY(owner,id,hop)
                  ) WITHOUT ROWID",
                &[],
            )?;
            if !db.execute(
                c"INSERT INTO zembed_net_owners(owner,ceiling,used) VALUES(?,?,0)",
                &[Blob(owner.as_bytes()), Int(ceiling)],
            )? {
                return Err(Error::Uncertain);
            }
            Ok(())
        })?;
        Ok(Self {
            db: Mutex::new(db),
            owner: owner.to_owned(),
        })
    }

    /// Resume an existing owner without creating a file, tables or allowance.
    ///
    /// # Errors
    /// Returns invalid for a bad path or owner, or uncertain if the owner cannot be read.
    pub fn reopen(path: impl AsRef<Path>, owner: &str) -> Result<Self, Error> {
        let mut db = connect(path.as_ref(), owner, false)?;
        db.query(
            c"SELECT 1 FROM zembed_net_owners WHERE owner=? AND used BETWEEN 0 AND ceiling
              AND ceiling <= 4294967295",
            &[Blob(owner.as_bytes())],
            |_| Ok(()),
        )?
        .ok_or(Error::Uncertain)?;
        Ok(Self {
            db: Mutex::new(db),
            owner: owner.to_owned(),
        })
    }

    /// Replay or reserve one dispatch against both absolute ceilings before any transport I/O.
    /// A spent allowance returns a limit without consuming the key.
    pub fn claim(&self, key: &Effect) -> Claim {
        let Ok(mut db) = self.db.lock() else {
            return Claim::Uncertain;
        };
        let owner = self.owner.as_bytes();
        let id = key.id.as_bytes();
        let binding = key.binding.as_bytes();
        let prior = |db: &mut Db| {
            db.query(
                c"SELECT binding,plan,outcome FROM zembed_net_hops
                  WHERE owner=? AND id=? AND hop=?",
                &[Blob(owner), Blob(id), Int(key.hop)],
                |row| {
                    if row.blob(0)? != Some(binding) || row.blob(1)? != Some(&key.plan) {
                        return Ok(Claim::Conflict);
                    }
                    row.blob(2)?.map_or(Ok(Claim::Uncertain), decode)
                },
            )
        };
        // Never replay an uncommitted outcome after a failed rollback.
        if !db.autocommit() {
            return Claim::Uncertain;
        }
        // A WAL snapshot can replay a committed row. Only a miss under the lock can reserve.
        match prior(&mut db) {
            Ok(Some(result)) => return result,
            Err(_) => return Claim::Uncertain,
            Ok(None) => {}
        }
        db.transaction(|db| {
            if let Some(result) = prior(db)? {
                return Ok(result);
            }
            if !db.execute(
                c"UPDATE zembed_net_owners SET used=used+1 WHERE owner=?
                  AND used < ceiling AND used < ?",
                &[Blob(owner), Int(key.ceiling)],
            )? {
                return Ok(Claim::Saved(Err(Error::Limit)));
            }
            if !db.execute(
                c"INSERT INTO zembed_net_hops(owner,id,hop,binding,plan) VALUES(?,?,?,?,?)",
                &[
                    Blob(owner),
                    Blob(id),
                    Int(key.hop),
                    Blob(binding),
                    Blob(&key.plan),
                ],
            )? {
                return Err(Error::Uncertain);
            }
            Ok(Claim::Fresh)
        })
        .unwrap_or(Claim::Uncertain)
    }

    /// Save a matching pending hop once. Return false if the outcome cannot be committed.
    pub fn finish(&self, key: &Effect, outcome: &Result<Reply, Error>) -> bool {
        let answer = match outcome {
            Ok(reply) => Save::Response(reply),
            Err(Error::Limit) => Save::Error("limit"),
            Err(Error::Timeout) => Save::Error("timeout"),
            Err(Error::Transport) => Save::Error("transport"),
            Err(Error::Cancelled) => Save::Error("cancelled"),
            Err(_) => return false,
        };
        let Ok(bytes) = serde_json::to_vec(&answer) else {
            return false;
        };
        let Ok(mut db) = self.db.lock() else {
            return false;
        };
        db.transaction(|db| {
            db.execute(
                c"UPDATE zembed_net_hops SET outcome=? WHERE owner=? AND id=? AND hop=?
                  AND binding=? AND plan=? AND outcome IS NULL",
                &[
                    Blob(&bytes),
                    Blob(self.owner.as_bytes()),
                    Blob(key.id.as_bytes()),
                    Int(key.hop),
                    Blob(key.binding.as_bytes()),
                    Blob(&key.plan),
                ],
            )
        })
        .unwrap_or(false)
    }
}

fn connect(path: &Path, owner: &str, create: bool) -> Result<Db, Error> {
    let path = path.to_str().ok_or(Error::Invalid)?;
    if !(1..=256).contains(&owner.len())
        || matches!(path, "" | ":memory:")
        || path.starts_with("file:")
    {
        return Err(Error::Invalid);
    }
    let path = CString::new(path).map_err(|_| Error::Invalid)?;
    Db::open(&path, create)
}

// Guest replies use byte arrays. Only the journal uses hex and puts status first.
#[derive(Serialize, Deserialize)]
#[serde(remote = "Reply", deny_unknown_fields)]
struct Wire {
    status: u16,
    protocol: String,
    reason: String,
    headers: Vec<(String, String)>,
    #[serde(with = "hex")]
    body: Vec<u8>,
}

#[derive(Serialize)]
#[serde(rename_all = "lowercase")]
enum Save<'a> {
    Response(#[serde(with = "Wire")] &'a Reply),
    Error(&'static str),
}

#[derive(Deserialize)]
#[serde(rename_all = "lowercase")]
enum Saved {
    Response(#[serde(with = "Wire")] Reply),
    Error(Error),
}

fn decode(bytes: &[u8]) -> Result<Claim, Error> {
    // One MiB in hex, plus 128 KiB for escaped response metadata.
    if bytes.len() > (2 << 20) + (128 << 10) {
        return Err(Error::Uncertain);
    }
    match serde_json::from_slice(bytes) {
        Ok(Saved::Response(reply)) => Ok(Claim::Saved(Ok(reply))),
        Ok(Saved::Error(
            e @ (Error::Limit | Error::Timeout | Error::Transport | Error::Cancelled),
        )) => Ok(Claim::Saved(Err(e))),
        _ => Err(Error::Uncertain),
    }
}
