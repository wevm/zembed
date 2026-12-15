//! Let the sandbox run its own tools and answer only the calls the harness owns.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
};
use zembed::{Call, Output, Sandbox, Value, json, sandbox};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let sandbox = Sandbox::create(sandbox::Create {
        tools: vec![
            sandbox::javascript(),
            sandbox::tool("weather").action("today", |_, _: Value| async { Ok(json!("sunny")) }),
        ],
        ..Default::default()
    })?;

    // The sandbox supplies `weather`, so `next` runs it. `approve` reaches the harness.
    let mut cell = sandbox.js.spawn(
        "const sky = await tools.weather.today()
         const ok = await tools.approve({ plan: 'picnic', sky })
         text(ok ? 'picnic is on' : 'stay in')",
    )?;
    let mut out = io::stdout().lock();
    while let Some(state) = block(cell.next())? {
        let calls = state.pending.clone();
        for call in calls {
            if let Call::Tool {
                id, tool, input, ..
            } = call
            {
                writeln!(out, "{tool} {input}")?;
                cell.resolve(id, true)?;
            }
        }
    }
    let run = cell.result().ok_or("no result")??;
    assert_eq!(run.output, [Output::Text("picnic is on".into())]);
    writeln!(out, "{:?}", run.output)?;
    Ok(())
}

// Poll on this thread and park between wakes. Any executor can drive `next` instead.
fn block<F: Future>(future: F) -> F::Output {
    struct Parker(std::thread::Thread);
    impl Wake for Parker {
        fn wake(self: Arc<Self>) {
            self.0.unpark();
        }
    }
    let mut future = pin!(future);
    let waker = Waker::from(Arc::new(Parker(std::thread::current())));
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut Context::from_waker(&waker)) {
            return output;
        }
        std::thread::park();
    }
}
