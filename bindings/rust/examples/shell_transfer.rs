//! Drive the shell transfer test over a single-flight ASCII pipe.
use std::fmt::Write as _;
use std::io::{self, BufRead, Read, Write};
use std::sync::Arc;
use zembed::{
    Os, os,
    os::mount::{Binding, Error, Grants, Mount, Op, Reply, Request, Worker},
    os::shell::{AdvanceError, Output},
    recovery::{Error as StoreError, Exchange, Head, Store},
};

struct Pipe(Binding);

fn rpc(line: &str) -> Result<String, Error> {
    if line.contains(['\r', '\n']) {
        return Err(Error::Invalid);
    }
    let mut output = io::stdout().lock();
    writeln!(output, "{line}").map_err(|_| Error::Unavailable)?;
    output.flush().map_err(|_| Error::Unavailable)?;
    let mut response = String::new();
    // A hex head needs twice the bridge capacity, plus a decimal token and delimiters.
    io::stdin()
        .lock()
        .take((10 << 20) + 32)
        .read_line(&mut response)
        .map_err(|_| Error::Unavailable)?;
    if response.pop() != Some('\n') {
        return Err(Error::Invalid);
    }
    match response.as_str() {
        "uncertain" => Err(Error::Uncertain),
        "conflict" => Err(Error::Conflict),
        "not-found" => Err(Error::NotFound),
        "denied" => Err(Error::Denied),
        _ => Ok(response),
    }
}

fn hex(bytes: &[u8]) -> String {
    let mut result = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        let _ = write!(result, "{byte:02x}");
    }
    result
}

impl Worker for Pipe {
    fn supports_create(&self) -> bool {
        true
    }

    fn binding(&self) -> Binding {
        self.0.clone()
    }

    fn claim(&self, b: &Binding, g: Grants) -> Result<u32, Error> {
        rpc(&format!(
            "claim\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
            b.tenant, b.provider, b.workspace, b.incarnation, g.read, g.write, g.max_bytes
        ))?
        .parse()
        .map_err(|_| Error::Invalid)
    }

    fn execute(&self, epoch: u32, request: &Request) -> Result<Reply, Error> {
        let op = match request.op {
            Op::Append => "append",
            Op::Create => "create",
            Op::List => "list",
            Op::Read => "read",
            Op::Remove => "remove",
            Op::Replace => "replace",
        };
        let bytes = std::str::from_utf8(&request.bytes).map_err(|_| Error::Invalid)?;
        if bytes.contains('\t') || request.path.contains('\t') || request.id.contains('\t') {
            return Err(Error::Invalid);
        }
        let response = rpc(&format!(
            "execute\t{epoch}\t{op}\t{}\t{}\t{bytes}\t{}",
            request.id,
            request.path,
            request.expected_revision.unwrap_or(0)
        ))?;
        let (revision, data) = response.split_once('\t').ok_or(Error::Invalid)?;
        Ok(Reply {
            revision: revision.parse().map_err(|_| Error::Invalid)?,
            bytes: data.as_bytes().to_vec(),
        })
    }
}

impl Store for Pipe {
    fn load(&self, job: &str) -> Result<Option<Head>, StoreError> {
        let response = rpc(&format!("load\t{job}")).map_err(|_| StoreError::Storage)?;
        if response == "0" {
            return Ok(None);
        }
        let (token, data) = response.split_once('\t').ok_or(StoreError::Storage)?;
        if data.len() % 2 != 0 {
            return Err(StoreError::Storage);
        }
        let bytes = data
            .as_bytes()
            .chunks_exact(2)
            .map(|pair| {
                let digits = std::str::from_utf8(pair).map_err(|_| StoreError::Storage)?;
                u8::from_str_radix(digits, 16).map_err(|_| StoreError::Storage)
            })
            .collect::<Result<_, _>>()?;
        Ok(Some(Head {
            token: token
                .parse::<std::num::NonZeroU64>()
                .map_err(|_| StoreError::Storage)?
                .get(),
            bytes,
        }))
    }

    fn compare_exchange(
        &self,
        job: &str,
        expected: Option<u64>,
        bytes: &[u8],
    ) -> Result<Exchange, StoreError> {
        match rpc(&format!(
            "save\t{job}\t{}\t{}",
            expected.unwrap_or(0),
            hex(bytes)
        )) {
            Ok(token) => Ok(Exchange::Stored(
                token
                    .parse::<std::num::NonZeroU64>()
                    .map_err(|_| StoreError::Storage)?
                    .get(),
            )),
            Err(Error::Uncertain) => Ok(Exchange::Uncertain),
            Err(Error::Conflict) => Ok(Exchange::Conflict),
            Err(_) => Err(StoreError::Storage),
        }
    }
}

fn run() -> Result<Output, AdvanceError> {
    let mut args = std::env::args().skip(1);
    let source = args.next().ok_or(AdvanceError::Invalid)?;
    let incarnation = args.next().ok_or(AdvanceError::Invalid)?;
    let write = args
        .next()
        .ok_or(AdvanceError::Invalid)?
        .parse()
        .map_err(|_| AdvanceError::Invalid)?;
    let pipe = Arc::new(Pipe(Binding {
        tenant: "demo".into(),
        provider: "sqlite".into(),
        workspace: "docs".into(),
        incarnation,
    }));
    let os = Os::create_lite(os::Create {
        programs: vec![os::fs(), os::sh()],
        mount: Some(Mount {
            binding: pipe.binding(),
            worker: pipe.clone(),
            grants: Grants {
                read: true,
                write,
                ..Grants::new(128)
            },
        }),
        ..Default::default()
    })
    .map_err(AdvanceError::Host)?;
    let scope = os
        .scope(os::Scope {
            programs: Some(vec![
                "fs".into(),
                "sh".into(),
                "cat".into(),
                "printf".into(),
            ]),
            limits: os::Limits {
                fuel: Some(100_000),
                memory_bytes: Some(8 << 20),
                ..Default::default()
            },
            ..Default::default()
        })
        .map_err(AdvanceError::Host)?;
    for _ in 0..256 {
        if let Some(output) = scope.sh.advance("script", &source, pipe.as_ref())? {
            return Ok(output);
        }
    }
    Err(AdvanceError::Host(os::HostError::Limit))
}

fn main() -> io::Result<()> {
    match run() {
        Ok(output) => writeln!(
            io::stdout(),
            "done\t{}\t{}\t{}",
            output.exit_code,
            hex(&output.stdout),
            hex(&output.stderr)
        ),
        Err(error) => {
            let code = match error {
                AdvanceError::Host(os::HostError::Mount(err)) => err.to_string(),
                AdvanceError::Host(err) => err.to_string(),
                AdvanceError::Store(err) => format!("{err:?}"),
                other => other.to_string(),
            };
            writeln!(io::stdout(), "error\t{}", code.to_ascii_lowercase())
        }
    }
}
