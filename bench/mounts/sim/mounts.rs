//! Connect the SDK to the simulator's own store and a private Nanocode gate log.
use nanocode_gatelog::{GateStore, Head, Session};
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Caps, Store};
use std::{
    fs,
    io::Write,
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
};
use zembed::{
    Os,
    os::{
        self,
        mount::{Binding, Error, Grants, Mount, Reply, Request, Worker},
    },
};
use zembed_nanocode::Workspace;

const GRANTS: Grants = Grants {
    read: true,
    write: true,
    max_bytes: 65536,
};

// The simulator stores /w/file as w/file. The adapter normally mounts the store root.
struct Subtree(Workspace);

impl Worker for Subtree {
    fn binding(&self) -> Binding {
        self.0.binding()
    }
    fn claim(&self, binding: &Binding, grants: Grants) -> Result<u32, Error> {
        self.0.claim(binding, grants)
    }
    fn execute(&self, epoch: u32, request: &Request) -> Result<Reply, Error> {
        GRANTS.check(request)?;
        self.0.execute(
            epoch,
            &Request {
                path: format!("/w{}", request.path),
                ..request.clone()
            },
        )
    }
}

pub(crate) struct Probe {
    store: Arc<dyn Store>,
    gates: Arc<dyn GateStore>,
    binding: Binding,
    caps: Caps,
    dir: PathBuf,
}

impl Probe {
    pub(crate) fn new(store: Arc<dyn Store>, key: &str, caps: Caps) -> Result<Self, String> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let dir = PathBuf::from(std::env::var_os("MOUNT_RUN").ok_or("missing MOUNT_RUN")?)
            .join(format!("{key}-{}", NEXT.fetch_add(1, Ordering::Relaxed)));
        fs::create_dir(&dir).map_err(|e| e.to_string())?;
        fs::create_dir(dir.join("owner")).map_err(|e| e.to_string())?;
        let gates = block_on(nanocode_store_sqlite::home_gates(&dir)).map_err(|e| e.to_string())?;
        let binding = Binding {
            tenant: "sim".into(),
            provider: "nanocode".into(),
            workspace: key.into(),
            incarnation: "subtree-w".into(),
        };
        let probe = Self {
            store,
            gates,
            binding,
            caps,
            dir,
        };
        probe
            .worker(probe.store.clone())
            .provision()
            .map_err(|e| e.to_string())?;
        Ok(probe)
    }

    fn worker(&self, store: Arc<dyn Store>) -> Workspace {
        Workspace::new(
            store,
            self.binding.clone(),
            self.caps,
            GRANTS,
            self.dir.join("owner"),
        )
        .with_gates(self.gates.clone())
    }

    pub(crate) fn owner(&self) -> Result<Os, String> {
        self.os(self.store.clone())
    }

    pub(crate) fn os(&self, store: Arc<dyn Store>) -> Result<Os, String> {
        Os::create_lite(os::Create {
            programs: vec![os::fs()],
            mount: Some(Mount {
                binding: self.binding.clone(),
                grants: GRANTS,
                worker: Arc::new(Subtree(self.worker(store))),
            }),
            ..os::Create::default()
        })
        .map_err(|e| e.to_string())
    }

    fn session(&self) -> Result<Session, String> {
        let file = fs::File::open(self.dir.join("owner/claim")).map_err(|e| e.to_string())?;
        let claim: serde_json::Value = serde_json::from_reader(file).map_err(|e| e.to_string())?;
        let name = claim
            .pointer("/gates/session")
            .and_then(serde_json::Value::as_str);
        Ok(Session::new(name.ok_or("missing journal session")?))
    }

    fn head(&self) -> Result<Head, String> {
        Ok(block_on(self.gates.tip(&self.session()?))
            .map_err(|e| e.to_string())?
            .ok_or("no gate head")?
            .head)
    }

    // SQLite's sole writer caches the session slot only on claim. Reattach after dropping owners.
    pub(crate) fn reopen(mut self) -> Result<Self, String> {
        let session = self.session()?;
        let head = self.head()?;
        assert_eq!(Arc::strong_count(&self.gates), 1);
        drop(self.gates);
        self.gates =
            block_on(nanocode_store_sqlite::home_gates(&self.dir)).map_err(|e| e.to_string())?;
        assert_eq!(self.head()?, head);
        assert_eq!(
            block_on(self.gates.claim(&session)).map_err(|e| e.to_string())?,
            head
        );
        Ok(self)
    }

    pub(crate) fn appends(&self) -> Result<u64, String> {
        Ok(self.head()?.last)
    }

    pub(crate) fn report(&self, plan: &str) -> Result<(), String> {
        writeln!(
            std::io::stderr(),
            "MOUNT {} gates={}{}",
            self.binding.workspace,
            self.appends()?,
            plan
        )
        .map_err(|e| e.to_string())
    }
}
