//! Total an order with Python on the private files.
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
    let sandbox = Sandbox::create(
        sandbox::Create::default()
            .tools(vec![sandbox::fs(), sandbox::python()])
            .files(vec![(
                "/work/order.csv".into(),
                b"apple,3,0.5\npear,2,1.25\n".to_vec(),
            )]),
    )?;

    // Python reads and writes the files the host sees. No code reaches the host.
    let result = sandbox
        .py
        .exec(
            "rows = [line.split(',') for line in open('order.csv')]\n\
         total = sum(int(n) * float(price) for _, n, price in rows)\n\
         open('total.txt', 'w').write(f'{total:.2f}')\n\
         print(total)",
            &sandbox::PythonOptions::default(),
        )
        .await?;
    assert_eq!(result.stdout, "4.0\n");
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
