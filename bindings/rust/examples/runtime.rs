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
use zembed::{Runtime, json, runtime};

fn main() -> Result<(), Box<dyn Error>> {
    block_on(price())
}

async fn price() -> Result<(), Box<dyn Error>> {
    let runtime = Runtime::with_tool(
        runtime::tool("market").action("price", |_, _: zembed::Value| async { Ok(json!(21)) }),
    )?;
    let view =
        runtime.scope(runtime::Scope::default().tools(vec!["js".into(), "market".into()]))?;
    assert_eq!(view.capabilities().permissions, None);

    // The last expression is the answer. A guest exception or denial returns a RunError.
    let run = view
        .js
        .exec_with(
            "const n: number = await tools.market.price();
             const child = await tools.js.exec(`2 * ${n}`, {tools: ['js']});
             child.value",
            runtime::Exec::default().fuel(100_000),
        )
        .await?;
    assert_eq!(run.value, Some(json!(42)));
    writeln!(io::stdout(), "{:?}", run.value)?;

    view.revoke();
    assert_eq!(
        view.fs.read_text("price", None).await,
        Err(runtime::HostError::Closed)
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
