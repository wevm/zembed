//! Exercise network recovery through the public SDK and independent SQLite connections.
#![cfg(feature = "sqlite")]

use std::{
    fs,
    future::Future,
    pin::pin,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    task::{Context, Poll, Waker},
};
use zembed::{
    Os,
    os::{
        self,
        net::{
            Claim, Deadline, Effect, Error, Fetch, Hop, Host, Method, Options, Reply, Request,
            Response, SqliteJournal,
        },
    },
};

struct Local {
    journal: SqliteJournal,
    sent: AtomicU32,
    binding: &'static str,
}

impl Host for Local {
    fn binding(&self) -> &str {
        self.binding
    }

    fn methods(&self) -> &[Method] {
        &[Method::Get]
    }

    fn claim(&self, key: &Effect) -> Claim {
        assert_ne!(key.ceiling, 0);
        self.journal.claim(key)
    }

    fn fetch(&self, hop: Hop, _: Deadline) -> Fetch<'_> {
        self.sent.fetch_add(1, Ordering::Relaxed);
        Box::pin(async move {
            match hop.url.as_str() {
                "https://local.test/error" => Err(Error::Timeout),
                "https://local.test/cut" => Err(Error::Cancelled),
                _ => Ok(Reply {
                    status: 200,
                    protocol: "HTTP/1.1".into(),
                    reason: "OK".into(),
                    headers: vec![("x".into(), "y".into()), ("x".into(), "é".into())],
                    body: vec![0, 255],
                }),
            }
        })
    }

    fn finish(&self, key: &Effect, answer: &Result<Reply, Error>) -> bool {
        let mut mismatch = key.clone();
        mismatch.binding.push('!');
        assert!(!self.journal.finish(&mismatch, answer));
        mismatch = key.clone();
        mismatch.plan.push(0);
        assert!(!self.journal.finish(&mismatch, answer));
        mismatch = key.clone();
        mismatch.ceiling = 0;
        assert!(&mismatch == key);
        // Leave one real reservation pending, as after a crash before save.
        if key.id == "cut" {
            return false;
        }
        assert!(self.journal.finish(&mismatch, answer));
        assert!(!self.journal.finish(key, &Err(Error::Limit)));
        true
    }
}

fn machine(
    journal: SqliteJournal,
    binding: &'static str,
) -> Result<(Os, Arc<Local>), os::HostError> {
    let host = Arc::new(Local {
        journal,
        sent: AtomicU32::new(0),
        binding,
    });
    let os = Os::create_lite(os::Create {
        net: Some(host.clone()),
        permissions: Some(os::Permissions {
            net: vec!["local.test".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    Ok((os, host))
}

fn request(os: &os::View, id: &str, path: &str) -> Result<Response, Error> {
    let request = Request::get(format!("https://local.test/{path}"));
    let mut work = pin!(os.net.request(request, Options::new(id)));
    let Poll::Ready(answer) = work.as_mut().poll(&mut Context::from_waker(Waker::noop())) else {
        return Err(Error::Unsupported);
    };
    answer
}

fn check_creation(path: &std::path::Path, owner: &str) {
    assert!(matches!(
        SqliteJournal::reopen(path, owner),
        Err(Error::Uncertain)
    ));
    assert!(!path.exists());
    for invalid in ["", &format!("{owner}x")] {
        assert!(matches!(
            SqliteJournal::create(path, invalid, 1),
            Err(Error::Invalid)
        ));
    }
}

fn expected() -> Response {
    Response {
        reply: Reply {
            status: 200,
            protocol: "HTTP/1.1".into(),
            reason: "OK".into(),
            headers: vec![("x".into(), "y".into()), ("x".into(), "é".into())],
            body: vec![0, 255],
        },
        url: "https://local.test/".into(),
        redirects: 0,
    }
}

#[test]
fn durable_network_allowance() -> Result<(), Box<dyn std::error::Error>> {
    let path = std::env::temp_dir().join(format!("zembed-net-{}.sqlite", std::process::id()));
    let owner = "é".repeat(128);
    check_creation(&path, &owner);
    let scope = |n| os::Scope {
        limits: os::Limits {
            network_requests: Some(n),
            ..Default::default()
        },
        ..Default::default()
    };
    {
        let (os, host) = machine(SqliteJournal::create(&path, &owner, 3)?, "a")?;
        assert_eq!(request(&os, "α", ""), Ok(expected()));
        let (peer, other) = machine(SqliteJournal::reopen(&path, &owner)?, "a")?;
        assert_eq!(
            request(&peer.scope(scope(1))?, "retry", "error"),
            Err(Error::Limit)
        );
        assert_eq!(request(&peer, "retry", "error"), Err(Error::Timeout));
        assert_eq!(request(&os, "cut", "cut"), Err(Error::Uncertain));
        assert_eq!(host.sent.load(Ordering::Relaxed), 2);
        assert_eq!(other.sent.load(Ordering::Relaxed), 1);
    }
    assert!(matches!(
        SqliteJournal::create(&path, &owner, 9),
        Err(Error::Conflict)
    ));
    assert!(matches!(
        SqliteJournal::reopen(&path, "other"),
        Err(Error::Uncertain)
    ));
    {
        let (os, host) = machine(SqliteJournal::reopen(&path, &owner)?, "a")?;
        assert_eq!(request(&os, "fresh", ""), Err(Error::Limit));
        assert_eq!(request(&os, "retry", "error"), Err(Error::Timeout));
        assert_eq!(request(&os, "cut", "cut"), Err(Error::Uncertain));
        assert_eq!(request(&os, "α", "changed"), Err(Error::Conflict));
        let (other, distinct) = machine(SqliteJournal::create(&path, "other", 1)?, "a")?;
        assert_eq!(request(&os.scope(scope(0))?, "α", ""), Err(Error::Limit));
        assert_eq!(request(&os.scope(scope(1))?, "α", ""), Ok(expected()));
        assert_eq!(request(&other, "α", ""), Ok(expected()));
        assert_eq!(distinct.sent.load(Ordering::Relaxed), 1);
        assert_eq!(host.sent.load(Ordering::Relaxed), 0);
        let (changed, _) = machine(SqliteJournal::reopen(&path, &owner)?, "b")?;
        assert_eq!(request(&changed, "α", ""), Err(Error::Conflict));
    }
    fs::remove_file(path)?;
    Ok(())
}

#[test]
#[ignore = "requires ZEMBED_NET_ZIG_DB from tests/network/sqlite.zig"]
fn replay_zig_network_database() -> Result<(), Box<dyn std::error::Error>> {
    let path = std::env::var("ZEMBED_NET_ZIG_DB")?;
    let (os, host) = machine(SqliteJournal::reopen(path, "tenant")?, "local")?;
    let mut response = expected();
    response.reply.headers = vec![("x".into(), "y".into())];
    assert_eq!(request(&os, "first", ""), Ok(response));
    assert_eq!(request(&os, "second", "timeout"), Err(Error::Timeout));
    assert_eq!(request(&os, "third", "cut"), Err(Error::Uncertain));
    assert_eq!(request(&os, "first", "other"), Err(Error::Conflict));
    assert_eq!(request(&os, "fourth", ""), Err(Error::Limit));
    assert_eq!(host.sent.load(Ordering::Relaxed), 0);
    Ok(())
}
