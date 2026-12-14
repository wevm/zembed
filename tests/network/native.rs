//! Send one command through the public SDK or reopen its reply for native.mjs.
use std::{
    future::Future,
    io::{self, Read, Write},
    net::{Ipv4Addr, TcpStream},
    pin::pin,
    sync::{
        Arc,
        atomic::{AtomicU32, Ordering},
    },
    task::{Context, Poll, Waker},
    time::Duration,
};
use zembed::{
    Os,
    os::{
        self,
        net::{
            Claim, Deadline, Effect, Error, Fetch, Hop, Host, Method, Options, Reply, SqliteJournal,
        },
    },
};

struct Local {
    binding: String,
    journal: SqliteJournal,
    sends: AtomicU32,
}

impl Host for Local {
    fn binding(&self) -> &str {
        &self.binding
    }

    fn methods(&self) -> &[Method] {
        &[Method::Get, Method::Post]
    }

    fn claim(&self, key: &Effect) -> Claim {
        self.journal.claim(key)
    }

    fn fetch(&self, hop: Hop, _: Deadline) -> Fetch<'_> {
        self.sends.fetch_add(1, Ordering::Relaxed);
        Box::pin(async move { exchange(&self.binding, &hop).map_err(|_| Error::Transport) })
    }

    fn finish(&self, key: &Effect, answer: &Result<Reply, Error>) -> bool {
        self.journal.finish(key, answer)
    }
}

// Only the fixture's fixed-length, connection-close responses enter this adapter.
fn exchange(port: &str, hop: &Hop) -> Result<Reply, Box<dyn std::error::Error>> {
    let path = hop
        .url
        .strip_prefix("https://local.test/")
        .ok_or("origin")?;
    let method = match hop.method {
        Method::Get => "GET",
        Method::Post => "POST",
        _ => return Err("method".into()),
    };
    let mut stream = TcpStream::connect((Ipv4Addr::LOCALHOST, port.parse()?))?;
    stream.set_read_timeout(Some(Duration::from_secs(5)))?;
    stream.set_write_timeout(Some(Duration::from_secs(5)))?;
    let mut head = format!("{method} /{path} HTTP/1.1\r\nHost: local.test\r\n");
    for (name, value) in &hop.headers {
        use std::fmt::Write;
        write!(head, "{name}: {value}\r\n")?;
    }
    write!(
        stream,
        "{head}Connection: close\r\nContent-Length: {}\r\n\r\n",
        hop.body.len()
    )?;
    stream.write_all(&hop.body)?;

    let mut bytes = Vec::new();
    stream
        .take(u64::from(hop.max_response_bytes) + 4096)
        .read_to_end(&mut bytes)?;
    let end = bytes
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or("header")?;
    let (head, _) = bytes.split_at(end);
    let mut lines = std::str::from_utf8(head)?.split("\r\n");
    assert_eq!(lines.next(), Some("HTTP/1.1 200 OK"));
    let mut headers = Vec::new();
    let mut size = None;
    for line in lines {
        let (name, value) = line.split_once(": ").ok_or("header")?;
        if name == "Content-Length" {
            size = Some(value.parse::<u32>()?);
        }
        headers.push((name.into(), value.into()));
    }
    let body = bytes.split_off(end + 4);
    assert_eq!(size, Some(u32::try_from(body.len())?));
    Ok(Reply {
        protocol: "HTTP/1.1".into(),
        status: 200,
        reason: "OK".into(),
        headers,
        body,
    })
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<_> = std::env::args().skip(1).collect();
    let [port, path, mode, id, argv @ ..] = args.as_slice() else {
        return Err("expected port database mode id command".into());
    };
    let journal = if mode == "create" {
        SqliteJournal::create(path, "native", 8)?
    } else {
        SqliteJournal::reopen(path, "native")?
    };
    let host = Arc::new(Local {
        binding: port.clone(),
        journal,
        sends: AtomicU32::new(0),
    });
    let os = Os::create_lite(os::Create {
        net: Some(host.clone()),
        permissions: Some(os::Permissions {
            net: vec!["local.test".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let mut body = Vec::new();
    io::stdin().take(65537).read_to_end(&mut body)?;
    let mut work = pin!(os.net.command(argv, &body, Options::new(id)));
    let Poll::Ready(answer) = work.as_mut().poll(&mut Context::from_waker(Waker::noop())) else {
        return Err("synchronous fixture returned pending".into());
    };
    let response = answer?;
    assert_eq!(
        host.sends.load(Ordering::Relaxed),
        u32::from(mode != "replay")
    );
    assert_eq!(response.reply.status, 200);
    assert_eq!(response.redirects, 0);
    io::stdout().write_all(&response.reply.body)?;
    Ok(())
}
