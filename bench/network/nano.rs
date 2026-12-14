//! Run Nanocode 3bd6e6f9's shell through the scoped Rust SDK and SQLite on loopback.
#[allow(dead_code)]
mod reference;

use nanocode_shell::{Failure, Fetch, Request, Response};
use serde_json::json;
use std::{
    cell::Cell,
    env,
    future::Future,
    io::{self, Write},
    pin::Pin,
    rc::Rc,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};
use zembed::{Os, os, os::net};

const COUNT: u32 = 50;

#[derive(Default)]
struct Times {
    claims: u32,
    finishes: u32,
    sends: u32,
    claim: Duration,
    finish: Duration,
}

struct Local {
    binding: String,
    fixture: reference::Fixture,
    journal: net::SqliteJournal,
    times: Mutex<Times>,
}

impl net::Host for Local {
    fn binding(&self) -> &str {
        &self.binding
    }

    fn methods(&self) -> &[net::Method] {
        &[net::Method::Get, net::Method::Post]
    }

    fn claim(&self, key: &net::Effect) -> net::Claim {
        let start = Instant::now();
        let claim = self.journal.claim(key);
        let elapsed = start.elapsed();
        let mut times = self.times.lock().unwrap();
        times.claim += elapsed;
        times.claims += 1;
        claim
    }

    fn finish(&self, key: &net::Effect, outcome: &Result<net::Reply, net::Error>) -> bool {
        let start = Instant::now();
        let committed = self.journal.finish(key, outcome);
        let elapsed = start.elapsed();
        let mut times = self.times.lock().unwrap();
        times.finish += elapsed;
        times.finishes += 1;
        committed
    }

    fn fetch(&self, mut hop: net::Hop, _: net::Deadline) -> net::Fetch<'_> {
        self.times.lock().unwrap().sends += 1;
        Box::pin(async move {
            let method = match hop.method {
                net::Method::Get => "GET",
                net::Method::Post => "POST",
                _ => return Err(net::Error::Transport),
            };
            hop.headers.insert(0, ("Host".into(), "local.test".into()));
            let request = Request {
                url: hop.url,
                method: method.into(),
                headers: hop.headers,
                body: hop.body.into(),
                limit: hop.max_response_bytes.into(),
                follow: None,
                timeout: None,
            };
            let reply = self
                .fixture
                .exchange(request)
                .map_err(|_| net::Error::Transport)?;
            Ok(net::Reply {
                protocol: reply.protocol,
                status: reply.status,
                reason: reply.reason,
                headers: reply.headers,
                body: reply.body.to_vec(),
            })
        })
    }
}

struct Durable {
    scope: Rc<os::View>,
    index: Cell<u32>,
    vary: bool,
}

impl Fetch for Durable {
    fn fetch(
        &self,
        mut request: Request,
    ) -> Pin<Box<dyn Future<Output = Result<Response, Failure>>>> {
        let scope = self.scope.clone();
        let index = self.index.get();
        let vary = self.vary;
        Box::pin(async move {
            // Zig reserves Host for the transport. Verify it here and restore it only on dispatch.
            assert_eq!(
                request.headers.remove(0),
                ("Host".into(), "local.test".into())
            );
            let method = match request.method.as_str() {
                "GET" => net::Method::Get,
                "POST" => net::Method::Post,
                _ => return Err(Failure::Other("method".into())),
            };
            let direct = net::Request {
                method,
                url: request.url,
                headers: request.headers,
                body: request.body.to_vec(),
                follow: false,
            };
            let id = index.to_string();
            let mut options = net::Options::new(&id);
            options.timeout_ms = 5000;
            if vary {
                options.max_response_bytes -= index;
            }
            let response = scope
                .net
                .request(direct, options)
                .await
                .map_err(|e| Failure::Other(e.to_string()))?;
            let reply = response.reply;
            assert_eq!(reply.status, 200);
            assert_eq!(response.redirects, 0);
            assert!(reply.body.len() as u64 <= request.limit);
            Ok(Response {
                protocol: reply.protocol,
                status: reply.status,
                reason: reply.reason,
                headers: reply.headers,
                body: reply.body.into(),
                url: response.url,
                redirects: response.redirects,
            })
        })
    }
}

fn ms(time: Duration) -> f64 {
    time.as_secs_f64() * 1000.0
}

fn permissions() -> os::Permissions {
    os::Permissions {
        net: vec!["local.test".into()],
        ..Default::default()
    }
}

fn open(port: u16, path: &str) -> Result<(Arc<Local>, Os), Box<dyn std::error::Error>> {
    let host = Arc::new(Local {
        binding: format!("loopback:{port}"),
        fixture: reference::Fixture { port },
        journal: net::SqliteJournal::create(path, "bench", COUNT)?,
        times: Mutex::default(),
    });
    let os = Os::create_lite(os::Create {
        net: Some(host.clone()),
        permissions: Some(permissions()),
        limits: os::Limits {
            network_requests: Some(COUNT),
            ..Default::default()
        },
        ..Default::default()
    })?;
    Ok((host, os))
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = env::args().collect();
    let [_, port, case, path, flags @ ..] = args.as_slice() else {
        return Err("nano PORT git|post DB [vary]".into());
    };
    assert!(flags.is_empty() || flags == ["vary"]);
    assert!(matches!(case.as_str(), "post" | "git"));
    let (host, os) = open(port.parse()?, path)?;
    let scope = os.scope(os::Scope {
        permissions: Some(permissions()),
        ..Default::default()
    })?;
    let durable = Rc::new(Durable {
        scope: Rc::new(scope),
        index: Cell::new(0),
        vary: !flags.is_empty(),
    });
    let mut shell = reference::shell();
    shell.set_fetch(durable.clone());
    let script = reference::script(case);
    let mut report = json!({});
    for (phase, size, sends) in [("fresh", COUNT, COUNT), ("replay", COUNT * 5, 0)] {
        let mut samples = Vec::new();
        let mut outputs = Vec::new();
        let start = Instant::now();
        for i in 0..size {
            let before = Instant::now();
            durable.index.set(i % COUNT);
            outputs.push(reference::run(&mut shell, &script));
            samples.push(before.elapsed());
        }
        let batch = start.elapsed();
        let times = std::mem::take(&mut *host.times.lock().unwrap());
        assert_eq!(times.claims, size);
        assert_eq!(times.finishes, sends);
        assert_eq!(times.sends, sends);
        let fresh = (phase == "fresh").then(|| samples.iter().copied().map(ms).collect::<Vec<_>>());
        samples.sort_unstable();
        report[phase] = json!({
            "size": size, "sends": times.sends, "batchMs": ms(batch),
            "p95Ms": ms(samples[(size * 95).div_ceil(100) as usize - 1]),
            "claims": times.claims, "finishes": times.finishes,
            "claimMs": ms(times.claim), "finishMs": ms(times.finish),
        });
        if let Some(values) = fresh {
            report[phase]["samplesMs"] = json!(values);
        }
        let mut stdout = io::stdout().lock();
        for output in outputs {
            stdout.write_all(&output)?;
        }
        stdout.flush()?;
    }
    writeln!(io::stderr(), "{report}")?;
    Ok(())
}
