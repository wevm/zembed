//! Drive the public Rust mount over the transfer test's single-flight ASCII pipe.
use std::io::{self, BufRead, Read, Write};
use std::sync::Arc;
use zembed::{
    Os, os,
    os::mount::{Binding, Error, Grants, Mount, Op, Reply, Request, Worker},
};

struct Pipe;

fn rpc(line: &str) -> Result<String, Error> {
    let mut output = io::stdout().lock();
    writeln!(output, "{line}").map_err(|_| Error::Unavailable)?;
    output.flush().map_err(|_| Error::Unavailable)?;
    let mut response = String::new();
    io::stdin()
        .lock()
        .take(128)
        .read_line(&mut response)
        .map_err(|_| Error::Unavailable)?;
    if response.pop() != Some('\n') {
        return Err(Error::Invalid);
    }
    Ok(response)
}

impl Worker for Pipe {
    fn binding(&self) -> Binding {
        Binding {
            tenant: "demo".into(),
            provider: "sqlite".into(),
            workspace: "docs".into(),
            incarnation: "first".into(),
        }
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
            Op::Read => "read",
            Op::Create | Op::Replace | Op::Remove | Op::List => return Err(Error::Unsupported),
        };
        let bytes = std::str::from_utf8(&request.bytes).map_err(|_| Error::Invalid)?;
        let response = rpc(&format!(
            "execute\t{epoch}\t{op}\t{}\t{}\t{bytes}",
            request.id, request.path
        ))?;
        let (revision, data) = response.split_once('\t').ok_or(Error::Invalid)?;
        Ok(Reply {
            revision: revision.parse().map_err(|_| Error::Invalid)?,
            bytes: data.as_bytes().to_vec(),
        })
    }
}

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let grants = Grants {
        read: true,
        write: true,
        ..Grants::new(16)
    };
    let os = Os::create_lite(os::Create {
        programs: vec![os::fs()],
        mount: Some(Mount {
            binding: Pipe.binding(),
            worker: Arc::new(Pipe),
            grants,
        }),
        ..Default::default()
    })?;
    let session = os.mount()?;
    let append = Request {
        id: "b".into(),
        path: "/w/log".into(),
        op: Op::Append,
        bytes: b"AB".to_vec(),
        expected_revision: None,
    };
    let saved = session.execute(&append)?;
    let fresh = session.execute(&Request {
        id: "read".into(),
        op: Op::Read,
        bytes: vec![],
        ..append.clone()
    })?;
    let scope = os.scope(os::Scope {
        mount: Some(Grants {
            write: false,
            ..grants
        }),
        ..Default::default()
    })?;
    assert_eq!(scope.mount()?.execute(&append), Err(Error::Denied));
    writeln!(
        io::stdout(),
        "done\t{}\t{}\t{}\t{}\tdenied",
        saved.revision,
        std::str::from_utf8(&saved.bytes)?,
        fresh.revision,
        std::str::from_utf8(&fresh.bytes)?
    )?;
    Ok(())
}
