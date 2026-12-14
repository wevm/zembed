//! Adapt bench/shell/live.rs with the embedded Python command from bench/os/nano.
use nanocode_shell::{
    Config, Ended, FileSystem, HostInfo, Identity, Limits, Machine, NoCommands, Script, Shell,
};
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Caps, MemStore, WorkspaceFs};
use std::{
    env,
    future::Future,
    io::{self, Write},
    pin::Pin,
    rc::Rc,
    sync::Arc,
    time::Duration,
};

#[global_allocator]
static HEAP: nanocode_python::Metered<std::alloc::System> =
    nanocode_python::Metered(std::alloc::System);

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

fn workspace() -> io::Result<WorkspaceFs> {
    let caps = Caps {
        file_bytes: 4096,
        workspace_bytes: 4096,
        paths: 32,
        ops: 8,
        path_bytes: 128,
    };
    let fs = block_on(WorkspaceFs::open(
        Arc::new(MemStore::new()),
        "live",
        caps,
        Rc::new(Clock),
    ))?;
    block_on(fs.mkdir(b"/w", 0o755).get())?;
    Ok(fs)
}

fn main() -> io::Result<()> {
    let fs = workspace()?;
    let arg = env::args().nth(2).ok_or(io::ErrorKind::InvalidInput)?;
    let mut fields = arg.split('\x1f');
    let source = fields.next().unwrap();
    let seeded = source != arg;
    while let Some(path) = fields.next() {
        let data = fields.next().unwrap();
        let absolute = format!("/w/{path}");
        for dir in ["/w/d", "/w/d/e"] {
            if absolute.starts_with(&format!("{dir}/")) {
                match block_on(fs.mkdir(dir.as_bytes(), 0o755).get()) {
                    Err(e) if e.kind() != io::ErrorKind::AlreadyExists => return Err(e),
                    _ => (),
                }
            }
        }
        block_on(
            fs.write(
                absolute.as_bytes(),
                data.as_bytes(),
                nanocode_shell::Write::New,
            )
            .get(),
        )?;
    }
    let budget = nanocode_python::Budget {
        steps: 1 << 24,
        time: Duration::from_secs(60),
        memory: Some(64 << 20),
        sleep: Duration::ZERO,
        depth: 64,
    };
    let mut shell = Shell::new(Config {
        fs: Rc::new(fs.clone()),
        commands: Rc::new(nanocode_python::Command::new(budget, Rc::new(NoCommands))),
        machine: Rc::new(Clock),
        identity: Identity {
            info: HostInfo::default(),
            pid: 1,
            user: b"user".to_vec(),
            group: b"user".to_vec(),
            home: b"/w".to_vec(),
        },
        limits: Limits {
            fuel: 1 << 24,
            output: 4096,
            file: 4096,
            // Match bench/os/nano/programs.rs for lists of 50 invocations.
            operations: 100_000,
            depth: 64,
            memory: 64 << 20,
        },
        env: vec![],
        cwd: b"/w".to_vec(),
        without: vec![],
        strict: false,
    });
    let ran = block_on(shell.run(
        Script {
            source: source.into(),
            name: b"bash".to_vec(),
            args: vec![],
            options: vec![],
            stdin: None,
        },
        4096,
    ));
    assert!(!ran.truncated);
    if seeded {
        block_on(fs.refresh())?;
        for path in [".keep", "a.txt", "b.txt", "d/c.txt", "d/e/f.txt"] {
            match block_on(fs.bytes(format!("/w/{path}").as_bytes())) {
                Ok(data) => io::stdout().write_all(&data)?,
                Err(e) if e.kind() == io::ErrorKind::NotFound => io::stdout().write_all(b"\x1e")?,
                Err(e) => return Err(e),
            }
            io::stdout().write_all(b"\x1f")?;
        }
    }
    io::stdout().write_all(&ran.stdout)?;
    io::stderr().write_all(&ran.stderr)?;
    match ran.ended {
        Ended::Exited(0) => Ok(()),
        Ended::Exited(n) => std::process::exit(n),
        end => Err(io::Error::other(format!("{end:?}"))),
    }
}
