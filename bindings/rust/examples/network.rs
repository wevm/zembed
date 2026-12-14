//! Offline GETs from a job and a guest. With SQLite, create then reopen one shared allowance.
#[cfg(not(feature = "sqlite"))]
use std::sync::Mutex;
use std::{
    future::Future,
    io::{self, Write},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Waker},
};
use zembed::{
    Os,
    os::{self, net},
};

type Answer = Result<net::Reply, net::Error>;

#[cfg(not(feature = "sqlite"))]
#[derive(Default)]
struct Local(Mutex<Option<(net::Effect, Option<Answer>)>>);

#[cfg(feature = "sqlite")]
struct Local(net::SqliteJournal);

impl net::Host for Local {
    fn binding(&self) -> &'static str {
        "local"
    }

    fn methods(&self) -> &[net::Method] {
        &[net::Method::Get]
    }

    #[cfg(feature = "sqlite")]
    fn claim(&self, key: &net::Effect) -> net::Claim {
        self.0.claim(key)
    }

    #[cfg(feature = "sqlite")]
    fn finish(&self, key: &net::Effect, outcome: &Answer) -> bool {
        self.0.finish(key, outcome)
    }

    #[cfg(not(feature = "sqlite"))]
    fn claim(&self, key: &net::Effect) -> net::Claim {
        let Ok(mut row) = self.0.lock() else {
            return net::Claim::Uncertain;
        };
        match row.as_ref() {
            None => {
                *row = Some((key.clone(), None));
                net::Claim::Fresh
            }
            Some((old, _)) if key != old => net::Claim::Conflict,
            Some((_, Some(answer))) => net::Claim::Saved(answer.clone()),
            _ => net::Claim::Uncertain,
        }
    }

    fn fetch(&self, hop: net::Hop, _: net::Deadline) -> net::Fetch<'_> {
        Box::pin(async move {
            if hop.url != "https://local.test/" || hop.max_response_bytes < 2 {
                return Err(net::Error::Transport);
            }
            Ok(net::Reply {
                protocol: "HTTP/1.1".into(),
                status: 200,
                reason: "OK".into(),
                headers: vec![],
                body: b"ok".to_vec(),
            })
        })
    }

    #[cfg(not(feature = "sqlite"))]
    fn finish(&self, key: &net::Effect, outcome: &Answer) -> bool {
        let Ok(mut row) = self.0.lock() else {
            return false;
        };
        let Some((old, answer)) = row.as_mut() else {
            return false;
        };
        if old != key || answer.is_some() {
            return false;
        }
        *answer = Some(outcome.clone());
        true
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // This example has no pending transport. Real applications supply platform sources.
    #[cfg(all(target_arch = "wasm32", target_os = "unknown"))]
    zembed::WasmHost {
        wall_ms: || 1_700_000_000_000.0,
        monotonic_ms: || 42.0,
        seed: || 7,
    }
    .install();
    #[cfg(feature = "sqlite")]
    {
        let path = std::env::temp_dir().join(format!("network-example-{}.db", std::process::id()));
        let first = Local(net::SqliteJournal::create(&path, "demo", 2)?);
        run(first, || {
            Ok(Local(net::SqliteJournal::reopen(&path, "demo")?))
        })?;
        std::fs::remove_file(path)?;
        Ok(())
    }
    #[cfg(not(feature = "sqlite"))]
    run(Local::default(), || Ok(Local::default()))
}

fn run(
    first: Local,
    reopen: impl FnOnce() -> Result<Local, net::Error>,
) -> Result<(), Box<dyn std::error::Error>> {
    let create = |host| os::Create {
        net: Some(Arc::new(host)),
        permissions: Some(os::Permissions {
            net: vec!["local.test".into()],
            ..Default::default()
        }),
        ..Default::default()
    };
    let jobs = Os::create_lite(create(first).programs(vec![os::network("curl")]))?;
    let mut job = pin!(jobs.command.exec_async(os::jobs::Options {
        name: "curl",
        args: &["https://local.test/"],
        network_id: Some("download"),
        ..Default::default()
    }));
    let mut cx = Context::from_waker(Waker::noop());
    let Poll::Ready(receipt) = job.as_mut().poll(&mut cx) else {
        return Err(io::Error::other("download did not finish").into());
    };
    let receipt = receipt?;
    assert_eq!(receipt.status, os::jobs::Status::Exited(0));
    assert_eq!(receipt.stdout, b"ok");
    let os = Os::create(create(reopen()?))?;
    let denied = os.scope(os::Scope {
        permissions: Some(os::Permissions::default()),
        ..Default::default()
    })?;
    let mut check = pin!(denied.js.exec(os::Exec {
        source: "await tools.fetch('https://local.test/')",
        network_id: Some("denied"),
        ..Default::default()
    }));
    let denied = (0..16)
        .find_map(|_| match check.as_mut().poll(&mut cx) {
            Poll::Pending => None,
            Poll::Ready(result) => Some(result),
        })
        .ok_or_else(|| io::Error::other("denial did not finish"))??;
    assert_eq!(
        denied.status,
        os::Outcome::Failed(os::Reason::PermissionDenied)
    );
    let mut run = pin!(os.js.exec(os::Exec {
        source: "text((await tools.fetch('https://local.test/')).body)",
        network_id: Some("example"),
        ..Default::default()
    }));
    // This host resolves immediately. Applications await the run on their executor.
    for _ in 0..16 {
        if let Poll::Ready(result) = run.as_mut().poll(&mut Context::from_waker(Waker::noop())) {
            let receipt = result?;
            assert_eq!(receipt.status, os::Outcome::Exited(0));
            assert_eq!(receipt.output, [zembed::Output::Text("[111,107]".into())]);
            writeln!(io::stdout(), "{:?}", receipt.output)?;
            return Ok(());
        }
    }
    Err(io::Error::other("fetch did not finish").into())
}
