//! Run Nanocode 3bd6e6f9's core/shell/src/net.rs over a loopback fixture instead of TLS.
use nanocode_shell::{
    Config, Ended, Failure, Fetch, HostInfo, Identity, Limits, Machine, MemFs, NoCommands, Request,
    Response, Script, Shell,
};
use nanocode_sync::block_on;
use std::{
    env,
    future::Future,
    io::{self, Read, Write},
    net::{Ipv4Addr, SocketAddr, TcpStream},
    pin::Pin,
    rc::Rc,
    time::Duration,
};

const LIMIT: u64 = 65536;
const TIMEOUT: Duration = Duration::from_secs(5);

struct Clock;

impl Machine for Clock {
    fn now(&self) -> Duration {
        Duration::from_secs(1)
    }
    fn sleep(&self, _: Duration) -> Pin<Box<dyn Future<Output = ()>>> {
        Box::pin(std::future::ready(()))
    }
    fn random(&self, bytes: &mut [u8]) {
        bytes.fill(4);
    }
}

pub(crate) struct Fixture {
    pub(crate) port: u16,
}

impl Fetch for Fixture {
    fn fetch(&self, request: Request) -> Pin<Box<dyn Future<Output = Result<Response, Failure>>>> {
        let result = self
            .exchange(request)
            .map_err(|e| Failure::Other(e.to_string()));
        Box::pin(std::future::ready(result))
    }
}

impl Fixture {
    pub(crate) fn exchange(&self, request: Request) -> io::Result<Response> {
        let expected = headers(&request);
        assert_eq!(request.headers.len(), expected.len());
        let path = request.url.strip_prefix("https://local.test").unwrap();
        let mut wire = format!("{} {path} HTTP/1.1\r\n", request.method).into_bytes();
        for ((key, value), &pair) in request.headers.iter().zip(expected) {
            assert_eq!((key.as_str(), value.as_str()), pair);
            write!(wire, "{key}: {value}\r\n")?;
        }
        if matches!(request.method.as_str(), "POST" | "PUT") {
            write!(wire, "Content-Length: {}\r\n", request.body.len())?;
        }
        wire.extend_from_slice(b"Connection: close\r\n\r\n");
        wire.extend_from_slice(&request.body);
        let addr = SocketAddr::from((Ipv4Addr::LOCALHOST, self.port));
        let mut stream = TcpStream::connect_timeout(&addr, TIMEOUT)?;
        stream.set_read_timeout(Some(TIMEOUT))?;
        stream.set_write_timeout(Some(TIMEOUT))?;
        stream.write_all(&wire)?;
        let mut bytes = Vec::new();
        stream.take(8192 + LIMIT + 1).read_to_end(&mut bytes)?;
        response(request, &bytes)
    }
}

fn headers(request: &Request) -> &'static [(&'static str, &'static str)] {
    const HOST: (&str, &str) = ("Host", "local.test");
    const AGENT: (&str, &str) = ("User-Agent", "git/2.50.1");
    const CURL: (&str, &str) = ("User-Agent", "curl/8.7.1");
    const ACCEPT: (&str, &str) = ("Accept", "*/*");
    let path = request
        .url
        .strip_prefix("https://local.test/")
        .expect("fixture");
    match (request.method.as_str(), path) {
        ("POST", "echo") => &[
            HOST,
            CURL,
            ACCEPT,
            ("Content-Type", "application/x-www-form-urlencoded"),
        ],
        ("HEAD", "head") | ("PUT", "end") => &[HOST, CURL, ACCEPT],
        ("GET", "get") => &[
            HOST,
            ("User-Agent", "Wget/1.25.0"),
            ACCEPT,
            ("Accept-Encoding", "identity"),
            ("X-Test", "wget"),
        ],
        (
            "GET",
            "repo.git/info/refs?service=git-upload-pack"
            | "repo.git/info/refs?service=git-receive-pack",
        ) => {
            assert!(request.body.is_empty());
            &[HOST, AGENT]
        }
        ("POST", "repo.git/git-upload-pack") => &[
            HOST,
            AGENT,
            ("Content-Type", "application/x-git-upload-pack-request"),
            ("Accept", "application/x-git-upload-pack-result"),
        ],
        ("POST", "repo.git/git-receive-pack") => &[
            HOST,
            AGENT,
            ("Content-Type", "application/x-git-receive-pack-request"),
            ("Accept", "application/x-git-receive-pack-result"),
        ],
        _ => panic!("unexpected request"),
    }
}

fn response(request: Request, bytes: &[u8]) -> io::Result<Response> {
    let invalid = io::ErrorKind::InvalidData;
    let end = bytes
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or(invalid)?;
    let body = &bytes[end + 4..];
    if end + 4 > 8192 || body.len() as u64 > LIMIT.min(request.limit) {
        return Err(invalid.into());
    }
    let mut lines = std::str::from_utf8(&bytes[..end])
        .map_err(|_| invalid)?
        .split("\r\n");
    if lines.next() != Some("HTTP/1.1 200 OK") {
        return Err(invalid.into());
    }
    let mut headers = Vec::new();
    let mut length = None;
    let mut content_type = false;
    for line in lines {
        let (key, value) = line.split_once(':').ok_or(invalid)?;
        let value = value.trim();
        match key.to_ascii_lowercase().as_str() {
            "content-length" if length.is_none() => length = Some(value),
            "content-type" if !content_type && !value.is_empty() => content_type = true,
            "transfer-encoding" | "content-length" | "content-type" => return Err(invalid.into()),
            _ => (),
        }
        headers.push((key.to_owned(), value.to_owned()));
    }
    let size = length.and_then(|n| n.parse::<u64>().ok());
    if !content_type
        || (if request.method == "HEAD" {
            !body.is_empty() || size.is_none()
        } else {
            size != Some(body.len() as u64)
        })
    {
        return Err(invalid.into());
    }
    Ok(Response {
        protocol: "HTTP/1.1".into(),
        status: 200,
        reason: "OK".into(),
        headers,
        body: body.to_vec().into(),
        url: request.url,
        redirects: 0,
    })
}

pub(crate) fn shell() -> Shell {
    Shell::new(Config {
        fs: Rc::new(MemFs::new(Rc::new(Clock))),
        commands: Rc::new(NoCommands),
        machine: Rc::new(Clock),
        identity: Identity {
            info: HostInfo::default(),
            pid: 1,
            user: b"user".to_vec(),
            group: b"user".to_vec(),
            home: b"/".to_vec(),
        },
        limits: Limits {
            fuel: 1 << 24,
            output: LIMIT,
            file: LIMIT,
            operations: 256,
            depth: 64,
            memory: 64 << 20,
        },
        env: vec![],
        cwd: b"/".to_vec(),
        without: vec![],
        strict: false,
    })
}

pub(crate) fn script(case: &str) -> Script {
    let (source, stdin) = match case {
        "post" => (
            "curl -s --data-binary @- https://local.test/echo",
            Some((0..=255u8).collect::<Vec<_>>().repeat(128).into()),
        ),
        "git" => ("git ls-remote --heads https://local.test/repo.git", None),
        "http" => (
            "curl -s -I https://local.test/head && \
             wget -q -O - --header='X-Test: wget' https://local.test/get && \
             curl -s -T - https://local.test/end",
            Some(vec![0, 255, 10, 128].into()),
        ),
        "remote" => (
            "git clone -q https://local.test/repo.git work && cd work && \
             git push -q origin main:copy && git rev-parse HEAD",
            None,
        ),
        _ => panic!("expected post, http, git or remote"),
    };
    Script {
        source: source.into(),
        name: b"bash".to_vec(),
        args: vec![],
        options: vec![],
        stdin,
    }
}

pub(crate) fn run(shell: &mut Shell, script: &Script) -> Vec<u8> {
    let ran = block_on(shell.run(
        Script {
            source: script.source.clone(),
            name: script.name.clone(),
            args: vec![],
            options: vec![],
            stdin: script.stdin.clone(),
        },
        4096,
    ));
    assert_eq!(
        ran.ended,
        Ended::Exited(0),
        "{}",
        String::from_utf8_lossy(&ran.stderr)
    );
    assert!(!ran.truncated);
    assert!(ran.stderr.is_empty());
    ran.stdout
}

fn main() -> io::Result<()> {
    let [_, port, case, count]: [String; 4] = env::args()
        .collect::<Vec<_>>()
        .try_into()
        .expect("reference PORT CASE COUNT");
    let port: u16 = port.parse().expect("port");
    let count: u32 = count.parse().expect("count");
    let script = script(&case);
    let mut shell = shell();
    shell.set_fetch(Rc::new(Fixture { port }));
    let mut stdout = io::stdout().lock();
    let start = std::time::Instant::now();
    let mut first = 0;
    for i in 0..count {
        stdout.write_all(&run(&mut shell, &script))?;
        stdout.flush()?;
        if i == 0 {
            first = start.elapsed().as_nanos();
        }
    }
    writeln!(io::stderr(), "[{first},{}]", start.elapsed().as_nanos())
}
