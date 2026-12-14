//! Recover a guarded edit and a frozen review after another owner appends to the file.
use zembed::{
    Os,
    os::{Create, HostError, Store, files::EditRequest},
};

fn main() -> Result<(), HostError> {
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    zembed::WasmHost {
        wall_ms: || 1_700_000_000_000.0,
        monotonic_ms: || 42.0,
        // This isolated example uses deterministic IDs. Supply fresh host entropy in production.
        seed: || {
            use std::sync::atomic::{AtomicU32, Ordering};
            static NEXT: AtomicU32 = AtomicU32::new(1);
            u64::from(NEXT.fetch_add(1, Ordering::Relaxed))
        },
    }
    .install();
    let store = Store::memory()?;
    let os = Os::create(Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        store: Some(store.clone()),
        ..Create::default()
    })?;
    let file = os.fs.read_text("log", None)?.file;
    let request = Some(EditRequest {
        stream: "review",
        sequence: 1,
    });
    let first = os.fs.edit_with_request(&file, "A", "B", false, request)?;
    let branch = os.fork()?;
    branch.fs.append_file(b"note", b"X")?;
    let review = branch.diff()?;
    branch.fs.append_file(b"note", b"Y")?;
    branch.close();
    let publish = Some(EditRequest {
        stream: "publish",
        sequence: 1,
    });
    let receipt = os.apply_with_request(&review, publish)?;
    let reader = os.scope(zembed::os::Scope {
        permissions: Some(zembed::os::files::Permissions {
            read: vec!["/work/note".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let handle = reader.fs.open(b"note")?;
    assert_eq!(reader.fs.rm(b"note"), Err(HostError::Denied));
    os.fs.rename(b"note", b"old")?;
    os.fs.rm(b"old")?;
    os.fs.append_file(b"note", b"new")?;
    assert_eq!(handle.read(1, None)?, b"X");
    let next = Os::restore(Create {
        store: Some(store),
        ..Create::default()
    })?;
    assert_eq!(os.fs.read_text("log", None), Err(HostError::OwnershipLost));
    next.fs.append_file(b"log", b"C")?;
    assert_eq!(
        next.fs.edit_with_request(&file, "A", "B", false, request)?,
        first
    );
    assert_eq!(next.fs.read_file(b"log", None)?, b"BC");
    assert_eq!(next.apply_with_request(&review, publish)?, receipt);
    assert_eq!(handle.close(), Err(HostError::OwnershipLost));
    assert_eq!(next.fs.read_file(b"note", None)?, b"new");
    Ok(())
}
