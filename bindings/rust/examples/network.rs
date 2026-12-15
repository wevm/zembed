//! Let a script fetch a price through one registered transport.
use std::{
    error::Error,
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{
    Output, Sandbox,
    net::Response,
    sandbox::{self, JavaScriptOptions, Library, files::Permissions},
};

fn main() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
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
            sandbox::network(|_| async {
                Ok(Response {
                    status: 200,
                    location: None,
                    body: b"21".to_vec(),
                })
            }),
        ],
        ..sandbox::Create::default()
    })?;

    // Each hop, including every redirect, passes the grant before the transport sees it.
    let result = block_on(sandbox.js.exec(
        "const price = await (await fetch('https://api.example.org/price')).text()
         text(2 * Number(price))",
    ))?;
    assert_eq!(result.output, [Output::Text("42".into())]);
    writeln!(io::stdout(), "{:?}", result.output)?;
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
