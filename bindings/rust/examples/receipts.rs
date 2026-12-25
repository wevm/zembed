//! Apply each backend change once, keyed on the operation ID of the guest call that made it.
use std::{
    collections::{BTreeMap, BTreeSet},
    sync::{Arc, Mutex, PoisonError},
};
use zembed::{
    Runtime, SpawnOptions,
    runtime::{
        self,
        files::backend::{Answer, Backend, Entry, Failure, Kind, Reply, Request, Stat},
    },
};

/// Invoices by path, and a receipt per change's operation ID and path.
#[derive(Default)]
struct Ledger {
    invoices: Mutex<BTreeMap<String, Vec<u8>>>,
    receipts: Mutex<BTreeSet<String>>,
}

impl Backend for Ledger {
    fn read(&self, path: &str) -> Result<Vec<u8>, Failure> {
        let invoices = self.invoices.lock().unwrap_or_else(PoisonError::into_inner);
        invoices.get(path).cloned().ok_or(Failure::NotFound)
    }

    fn list(&self, _: &str) -> Result<Vec<Entry>, Failure> {
        Ok(Vec::new())
    }

    fn stat(&self, path: &str) -> Result<Stat, Failure> {
        match path {
            "/" => Ok(Stat {
                kind: Kind::Directory,
                ..Stat::default()
            }),
            _ => Err(Failure::NotFound),
        }
    }

    // A replay sends a change again under the same ID, so its receipt answers it.
    fn change(&self, request: &Request, operation: &str) -> Answer {
        let Request::Write(path, data) = request else {
            return Answer::Now(Err(Failure::Denied));
        };
        let mut receipts = self.receipts.lock().unwrap_or_else(PoisonError::into_inner);
        if receipts.insert(format!("{operation} {path}")) {
            let mut invoices = self.invoices.lock().unwrap_or_else(PoisonError::into_inner);
            invoices.insert(path.clone(), data.clone());
        }
        Answer::Now(Ok(Reply::Done))
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let ledger = Arc::new(Ledger::default());
    let backend: Arc<dyn Backend> = ledger.clone();
    let runtime = Runtime::create(runtime::Create {
        tools: vec![
            runtime::javascript(),
            runtime::Tool::from(runtime::FsOptions {
                backend: Some(backend),
                ..Default::default()
            }),
        ],
        ..Default::default()
    })?;
    runtime.js.spawn_with(
        "require('node:fs').writeFileSync('invoice', 'paid')",
        SpawnOptions {
            id: Some("turn-7".into()),
            ..Default::default()
        },
    )?;
    let receipts = ledger
        .receipts
        .lock()
        .unwrap_or_else(PoisonError::into_inner);
    assert_eq!(*receipts, BTreeSet::from(["turn-7#1 /invoice".to_owned()]));
    let mut stdout = std::io::stdout().lock();
    std::io::Write::write_all(&mut stdout, b"turn-7#1 /invoice\n")?;
    Ok(())
}
