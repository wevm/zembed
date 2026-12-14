//! Direct conditional writes via Nanocode 3bd6e6f9 workspace-fs model.rs and store.rs.
mod driver;

use driver::{CAPS, Owner, Result};
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Batch, Blob, Failure, MemStore, Op, Store};
use std::{sync::Arc, time::SystemTime};

#[expect(
    clippy::unnecessary_wraps,
    reason = "The shared driver also opens fallible Os handles."
)]
fn open(owner: &Owner, _: bool) -> Result<Arc<MemStore>> {
    Ok(owner.store.clone())
}

#[expect(
    clippy::unnecessary_wraps,
    reason = "The shared driver also claims fallible mounts."
)]
fn connect(store: &Arc<MemStore>) -> Result<Arc<MemStore>> {
    Ok(store.clone())
}

fn edit(store: &MemStore, revision: u32, bytes: &[u8]) -> Result<Option<Vec<u8>>> {
    let head = block_on(store.load("live"))?;
    if head.version() != u64::from(revision) {
        return Ok(None);
    }
    let blob = Blob::new(bytes.to_vec().into());
    let now = SystemTime::now().duration_since(SystemTime::UNIX_EPOCH)?;
    let put = Op::Put {
        path: "file".into(),
        digest: *blob.digest(),
        size: u64::try_from(bytes.len())?,
        mode: 0o644,
        mtime_ns: i64::try_from(now.as_nanos())?,
    };
    let change = head.apply(head.version(), &[put], &CAPS)?;
    let batch = Batch::new(change, |_| Some(blob.clone())).map_err(Failure::Missing)?;
    let version = block_on(store.commit("live", &batch))?;
    assert_eq!(version, u64::from(revision + 1));
    Ok(Some(blob.bytes().to_vec()))
}

fn read(store: &MemStore, _: u32, revision: u32, bytes: &[u8]) -> Result<()> {
    driver::verify(store, revision, bytes)
}

fn resume(store: &MemStore, revision: u32, bytes: &[u8]) -> Result<()> {
    driver::verify(store, revision + 1, bytes)
}

fn main() -> Result<()> {
    driver::run()
}
