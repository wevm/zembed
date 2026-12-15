//! Run JavaScript with one granted price lookup.
use std::{
    error::Error,
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{Output, Sandbox, json, sandbox};

fn main() -> Result<(), Box<dyn Error>> {
    block_on(price())
}

async fn price() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::with_tool(
        sandbox::tool("market").action("price", |_, _: zembed::Value| async { Ok(json!(21)) }),
    )?;
    let view =
        sandbox.scope(sandbox::Scope::default().tools(vec!["js".into(), "market".into()]))?;
    assert_eq!(view.capabilities().permissions, None);

    // The script answers through text(). A guest exception or denial returns a RunError.
    let run = view
        .js
        .exec_with(
            "const n: number = await sandbox.market.price();
             const child = await sandbox.js.exec(`text(2 * ${n})`, {tools: ['js']});
             text(child.output[0].text)",
            sandbox::Exec::default().fuel(100_000),
        )
        .await?;
    assert_eq!(run.output, [Output::Text("42".into())]);
    writeln!(io::stdout(), "{:?}", run.output)?;

    view.revoke();
    assert_eq!(
        view.fs.read_text("price", None),
        Err(sandbox::HostError::Closed)
    );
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
