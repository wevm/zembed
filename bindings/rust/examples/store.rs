//! Recover a guarded edit after another owner appends to the same file.
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{
    Runtime,
    runtime::{Create, HostError, Store, files::EditRequest},
};

fn main() -> Result<(), HostError> {
    block_on(run())
}

async fn run() -> Result<(), HostError> {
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
    let runtime = Runtime::create(Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        store: Some(store.clone()),
        ..Create::default()
    })?;
    let file = runtime.fs.read_text("log", None).await?.file;
    let request = Some(EditRequest {
        stream: "review",
        sequence: 1,
    });
    let first = runtime
        .fs
        .edit_with_request(&file, "A", "B", false, request)
        .await?;
    let next = Runtime::restore(Create {
        store: Some(store),
        ..Create::default()
    })?;
    assert_eq!(
        runtime.fs.read_text("log", None).await,
        Err(HostError::OwnershipLost)
    );
    next.fs.append_file(b"log", b"C").await?;
    assert_eq!(
        next.fs
            .edit_with_request(&file, "A", "B", false, request)
            .await?,
        first
    );
    assert_eq!(next.fs.read_file(b"log", None).await?, b"BC");
    Ok(())
}

// Applications await file calls on their own executor. This one parks the thread between wakes.
fn block_on<F: Future>(future: F) -> F::Output {
    struct Unpark(Thread);
    impl Wake for Unpark {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }
    let waker = Arc::new(Unpark(thread::current())).into();
    let mut cx = Context::from_waker(&waker);
    let mut future = pin!(future);
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut cx) {
            return output;
        }
        thread::park();
    }
}
