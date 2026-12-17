//! Count the errors in a log with a shell pipeline on the private files.
use std::{
    error::Error,
    io::{self, Write},
};
use std::{
    future::Future,
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake},
    thread::{self, Thread},
};
use zembed::{Sandbox, sandbox};

fn main() -> Result<(), Box<dyn Error>> {
    block_on(run())
}

async fn run() -> Result<(), Box<dyn Error>> {
    let sandbox = Sandbox::create(sandbox::Create::default().tools(vec![sandbox::sh()]).files(
        vec![(
            "/work/app.log".into(),
            b"ok\nERROR disk\nok\nERROR net\n".to_vec(),
        )],
    ))?;

    // The shell and its utilities run in the sandbox. No command reaches the host.
    let result = sandbox
        .sh
        .exec("grep ERROR app.log | sort > errors.txt; wc -l < errors.txt")
        .await?;
    assert_eq!(result.stdout, "2\n");
    write!(io::stdout(), "{}", result.stdout)?;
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
