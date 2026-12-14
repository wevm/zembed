//! Compare the same five file versions, owner handoff and rejected edit on each path.
use cpu_time::ProcessTime;
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Caps, Entry, MemStore, Store};
use std::{env, fs, io::Write, path::PathBuf, sync::Arc, time::Instant};

pub(crate) type Result<T> = std::result::Result<T, Box<dyn std::error::Error>>;
pub(crate) const CAPS: Caps = Caps {
    file_bytes: 4096,
    workspace_bytes: 4096,
    paths: 32,
    ops: 8,
    path_bytes: 128,
};

pub(crate) struct Owner {
    pub(crate) store: Arc<MemStore>,
    pub(crate) path: PathBuf,
}

pub(crate) fn verify(store: &MemStore, revision: u32, bytes: &[u8]) -> Result<()> {
    let head = block_on(store.load("live"))?;
    assert_eq!(head.version(), u64::from(revision));
    let digest = head.get("file").and_then(Entry::digest).ok_or("no file")?;
    let held = block_on(store.blob(&digest))?;
    assert_eq!(held.bytes().to_vec(), bytes);
    Ok(())
}

struct Timer(Instant, ProcessTime);

impl Timer {
    fn start() -> Self {
        Self(Instant::now(), ProcessTime::now())
    }

    fn report(self, owners: &[Owner], phase: &str, conflicts: u32) -> Result<()> {
        let cpu = self.1.elapsed().as_nanos();
        let wall = self.0.elapsed().as_nanos();
        let status = fs::read_to_string("/proc/self/status")?;
        let rss = status
            .lines()
            .find_map(|line| line.strip_prefix("VmHWM:"))
            .and_then(|line| line.split_whitespace().next())
            .ok_or("no RSS")?
            .parse::<u64>()?
            * 1024;
        let mut retained = 0_u64;
        for owner in owners {
            if owner.path.try_exists()? {
                let mut receipts = 0;
                for file in fs::read_dir(&owner.path)? {
                    let file = file?;
                    retained += file.metadata()?.len();
                    if file.path().extension().is_some_and(|ext| ext == "result") {
                        receipts += 1;
                    }
                }
                let expected = match phase {
                    "cold" => 1,
                    "warm" => 5,
                    "read" | "resume" => 9,
                    "stale" => 10,
                    _ => return Err("unknown phase".into()),
                };
                assert_eq!(receipts, expected);
            }
        }
        writeln!(
            std::io::stdout(),
            "{phase},{wall},{cpu},{rss},{retained},{conflicts}"
        )?;
        Ok(())
    }
}

pub(crate) fn run() -> Result<()> {
    let n = env::args()
        .nth(1)
        .ok_or("missing owner count")?
        .parse::<u32>()?;
    if !matches!(n, 1 | 10 | 50) {
        return Err("bad owner count".into());
    }
    let initial = [b'A'; 4096];
    let edits = b"BCDE".map(|byte| [byte; 4096]);
    let start = Timer::start();
    let owners: Vec<_> = (0..n)
        .map(|i| Owner {
            store: Arc::new(MemStore::new()),
            path: PathBuf::from(i.to_string()),
        })
        .collect();
    {
        let handles = owners
            .iter()
            .map(|o| super::open(o, true))
            .collect::<Result<Vec<_>>>()?;
        let sessions = handles
            .iter()
            .map(super::connect)
            .collect::<Result<Vec<_>>>()?;
        for session in &sessions {
            assert_eq!(
                super::edit(session, 0, &initial)?.as_deref(),
                Some(initial.as_slice())
            );
        }
        start.report(&owners, "cold", 0)?;
        let warm = Timer::start();
        for (revision, bytes) in (1..=4).zip(&edits) {
            for session in &sessions {
                assert_eq!(
                    super::edit(session, revision, bytes)?.as_deref(),
                    Some(bytes.as_slice())
                );
            }
        }
        warm.report(&owners, "warm", 0)?;
        let reads = Timer::start();
        for pass in 0..4 {
            for session in &sessions {
                super::read(session, pass, 5, &[b'E'; 4096])?;
            }
        }
        reads.report(&owners, "read", 0)?;
    }
    reclaim(&owners)
}

fn reclaim(owners: &[Owner]) -> Result<()> {
    let handoff = Timer::start();
    let handles = owners
        .iter()
        .map(|o| super::open(o, false))
        .collect::<Result<Vec<_>>>()?;
    let sessions = handles
        .iter()
        .map(super::connect)
        .collect::<Result<Vec<_>>>()?;
    for session in &sessions {
        super::resume(session, 4, &[b'E'; 4096])?;
    }
    handoff.report(owners, "resume", 0)?;
    let stale = Timer::start();
    let mut conflicts = 0;
    for session in &sessions {
        assert!(super::edit(session, 1, &[b'X'; 4096])?.is_none());
        conflicts += 1;
    }
    stale.report(owners, "stale", conflicts)?;
    for owner in owners {
        verify(&owner.store, 5, &[b'E'; 4096])?;
    }
    Ok(())
}
