//! Let a script fetch a price through one registered transport, then replay its receipt.
use std::{
    error::Error,
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{
    Sandbox, json,
    net::Response,
    sandbox::{self, JavaScriptOptions, Library, files::Permissions},
};

fn main() -> Result<(), Box<dyn Error>> {
    let sent = Arc::new(AtomicU32::new(0));
    let count = Arc::clone(&sent);
    let sandbox = Sandbox::create(sandbox::Create {
        store: Some(sandbox::Store::memory()?),
        permissions: Some(Permissions {
            net: Some(vec!["api.example.org".into()]),
            ..Permissions::default()
        }),
        tools: vec![
            JavaScriptOptions {
                lib: vec![Library::Web],
                ..JavaScriptOptions::default()
            }
            .into(),
            // A local transport. A real one sends the request with an HTTP client.
            sandbox::network(move |_| {
                count.fetch_add(1, Ordering::Relaxed);
                async {
                    Ok(Response {
                        status: 200,
                        location: None,
                        body: b"21".to_vec(),
                    })
                }
            }),
        ],
        ..sandbox::Create::default()
    })?;

    // Each hop, including every redirect, passes the grant before the transport sees it.
    let job = "const price = await (await fetch('https://api.example.org/price')).text()
         2 * Number(price)";
    let named = || sandbox::Exec::default().id("quote-1");
    let result = block_on(sandbox.js.exec_with(job, named()))?;
    assert_eq!(result.value, Some(json!(42)));
    writeln!(io::stdout(), "{:?}", result.value)?;

    // A rerun under the same name reads the saved reply from the store.
    block_on(sandbox.js.exec_with(job, named()))?;
    assert_eq!(sent.load(Ordering::Relaxed), 1);

    // Only a reply an earlier owner lost waits for reconciliation, and this store holds none.
    assert_eq!(sandbox.net().uncertain()?.len(), 0);
    Ok(())
}

// Applications await runs on their own executor. This one parks the thread between wakes.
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
