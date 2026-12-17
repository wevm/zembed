//! Claim the Zig result, advance it and recover the earlier Wasm request.
use std::io::Read;
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{
    Sandbox,
    sandbox::{
        Create, Store,
        files::{Commit, EditRequest, Version},
    },
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    block_on(run())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let mut key = [0; 32];
    std::io::stdin().read_exact(&mut key)?;
    let sandbox = Sandbox::restore(Create {
        store: Some(Store::sqlite(
            &std::env::args().nth(1).ok_or("database")?,
            &key,
        )?),
        ..Create::default()
    })?;
    let mut file = sandbox.fs.read_text("log", None).await?.file;
    let (machine, revision) = file.version.stored().ok_or("missing identity")?;
    assert_eq!(revision, 3);
    file.version = Version::from_stored(machine, 2);
    sandbox.fs.append_file(b"log", b"C").await?;
    assert_eq!(
        sandbox
            .fs
            .edit_with_request(
                &file,
                "A",
                "B",
                false,
                Some(EditRequest {
                    stream: "review",
                    sequence: 1
                })
            )
            .await?,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: Version::from_stored(machine, 3)
        }
    );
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
