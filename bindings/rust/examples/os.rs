//! Run JavaScript with one granted price lookup.
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::{Os, Output, Tool, json, os};

fn main() -> io::Result<()> {
    let price: Tool<'static> = Box::new(|_, _| Box::pin(async { Ok(json!(21)) }));
    let os = Os::create(os::Create {
        programs: [os::javascript([("price".into(), price)].into())],
        permissions: Some(os::Permissions {
            run: vec!["js".into()],
            tools: vec!["price".into()],
        }),
        ..Default::default()
    })
    .map_err(io::Error::other)?;
    let mut run = pin!(os.js.exec(os::Exec {
        source: "text(2 * await tools.price())",
        ..Default::default()
    }));
    // This tool resolves immediately. Applications await the run on their executor.
    for _ in 0..16 {
        if let Poll::Ready(result) = run.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            let result = result.map_err(io::Error::other)?;
            assert_eq!(result.status, os::Outcome::Exited(0));
            assert_eq!(result.output, [Output::Text("42".into())]);
            os.close();
            return writeln!(io::stdout(), "{:?}", result.output);
        }
    }
    Err(io::Error::other("price did not finish"))
}
