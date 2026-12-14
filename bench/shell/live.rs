//! Run Nanocode 3bd6e6f9's workspacecrash.rs shell and serve the Zig mount on twin stores.
use nanocode_shell::{
    Config, Ended, FileSystem, HostInfo, Identity, Limits, Machine, NoCommands, Script, Shell,
    Write,
};
use nanocode_sync::block_on;
use nanocode_workspace_fs::{Caps, MemStore, WorkspaceFs};
use std::{
    env,
    future::Future,
    io::{self, BufRead, BufReader, Read, Write as _},
    pin::Pin,
    process::{Command, Stdio},
    rc::Rc,
    sync::Arc,
    time::Duration,
};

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
    block_on(fs.write(b"/w/.keep", b"a", Write::New).get())?;
    block_on(fs.write(b"/w/a.txt", b"abc", Write::New).get())?;
    Ok(fs)
}

fn reference(fs: &WorkspaceFs, source: &str) -> Vec<u8> {
    let mut shell = Shell::new(Config {
        fs: Rc::new(fs.clone()),
        commands: Rc::new(NoCommands),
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
            operations: 256,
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
    assert_eq!(ran.ended, Ended::Exited(0), "{ran:?}");
    assert!(!ran.truncated);
    assert!(ran.stderr.is_empty());
    ran.stdout
}

#[derive(Default, Debug)]
struct Calls {
    reads: u32,
    appends: u32,
    replaces: u32,
}

// One exclusive owner per store. Check the manifest version before each replacement,
// as in bench/mounts/nanocode/direct.rs. No other task can write between check and commit.
fn serve(fs: &WorkspaceFs, line: &str, calls: &mut Calls) -> io::Result<String> {
    let fields: Vec<_> = line.split('\t').collect();
    let [op, path, revision, data] = fields.as_slice() else {
        return Err(io::ErrorKind::InvalidData.into());
    };
    assert!(matches!(*path, "/w/.keep" | "/w/a.txt" | "/w/b.txt"));
    let path = path.as_bytes();
    match *op {
        "read" => {
            calls.reads += 1;
        }
        "append" => {
            calls.appends += 1;
            block_on(fs.write(path, data.as_bytes(), Write::Append).get())?;
        }
        "replace" => {
            calls.replaces += 1;
            assert_eq!(*revision, fs.version().to_string());
            block_on(fs.bytes(path))?;
            block_on(fs.write(path, data.as_bytes(), Write::Replace).get())?;
        }
        _ => return Err(io::ErrorKind::InvalidData.into()),
    }
    match block_on(fs.bytes(path)) {
        Ok(bytes) => Ok(format!(
            "{}\t{}",
            fs.version(),
            String::from_utf8_lossy(&bytes)
        )),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok("missing".into()),
        Err(err) => Err(err),
    }
}

struct ResultRow {
    status: String,
    stdout: Vec<u8>,
    calls: Calls,
}

fn candidate(fs: &WorkspaceFs, source: &str) -> io::Result<ResultRow> {
    let exe = env::args_os().nth(1).ok_or(io::ErrorKind::InvalidInput)?;
    let mut child = Command::new(exe)
        .arg(source)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()?;
    let mut input = child.stdin.take().ok_or(io::ErrorKind::BrokenPipe)?;
    let mut output = BufReader::new(child.stdout.take().ok_or(io::ErrorKind::BrokenPipe)?);
    let mut calls = Calls::default();
    for _ in 0..256 {
        let mut line = String::new();
        output.read_line(&mut line)?;
        let request = line
            .strip_suffix('\n')
            .ok_or(io::ErrorKind::UnexpectedEof)?;
        if let Some(status) = request.strip_prefix("end\t") {
            let mut stdout = Vec::new();
            output.read_to_end(&mut stdout)?;
            assert!(child.wait()?.success());
            return Ok(ResultRow {
                status: status.into(),
                stdout,
                calls,
            });
        }
        writeln!(input, "{}", serve(fs, request, &mut calls)?)?;
    }
    Err(io::ErrorKind::InvalidData.into())
}

fn contents(fs: &WorkspaceFs) -> io::Result<Vec<Option<Vec<u8>>>> {
    block_on(fs.refresh())?;
    ["/w/.keep", "/w/a.txt", "/w/b.txt"]
        .map(|path| match block_on(fs.bytes(path.as_bytes())) {
            Ok(data) => Ok(Some(data.to_vec())),
            Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(err) => Err(err),
        })
        .into_iter()
        .collect()
}

// Follow runtime/hands/src/auto.rs:commands for these literal command names only.
fn missing(source: &str) -> Option<String> {
    let found = psh_classify::classify(source);
    assert!(found.error.is_none());
    assert!(!found.commands.is_empty());
    found
        .commands
        .into_iter()
        .filter_map(|cmd| cmd.name)
        .find(|name| !nanocode_shell::has(name.as_bytes(), false))
}

// The script templates and Hand-only suffix come from workspacestack.rs:623-679.
const CASES: &[(&str, &str, &str)] = &[
    ("read", "cat /w/.keep; cat /w/a.txt", "ok"),
    ("redirect", "cat < /w/a.txt | cat", "ok"),
    ("append", "printf '%s' 'ab' >> /w/a.txt\ncat /w/a.txt", "ok"),
    (
        "append-new",
        "printf '%s' 'c' >> /w/b.txt\ncat /w/b.txt",
        "ok",
    ),
    (
        "overwrite",
        "printf '%s' 'ab' > /w/a.txt\nprintf '%s' 'c' > /w/a.txt\ncat /w/a.txt",
        "ok",
    ),
    (
        "late",
        "printf '%s' 'b' >> /w/a.txt; cargo build",
        "Unsupported",
    ),
    ("create", "printf '%s' 'c' > /w/b.txt", "NotFound"),
    ("list", "ls /w; cat /w/.keep", "Unsupported"),
    ("remove", "rm -f /w/a.txt", "Unsupported"),
];

fn main() -> io::Result<()> {
    let mut failures = 0;
    for &(name, source, expected) in CASES {
        let nano = workspace()?;
        let zig = workspace()?;
        let start = zig.version();
        // Nano routes the entire late script to a Hand. Do not execute the prefix locally.
        let absent = missing(source);
        assert_eq!(absent.as_deref(), (name == "late").then_some("cargo"));
        let stdout = if absent.is_some() {
            Vec::new()
        } else {
            reference(&nano, source)
        };
        let result = candidate(&zig, source)?;
        let same = contents(&nano)? == contents(&zig)? && result.stdout == stdout;
        let gap = matches!(name, "create" | "list" | "remove");
        let calls = &result.calls;
        let writes = match name {
            "append" | "append-new" => (1, 0),
            "overwrite" => (0, 2),
            _ => (0, 0),
        };
        let valid = result.status == expected
            && same != gap
            && (calls.appends, calls.replaces) == writes
            && (expected == "ok" || (zig.version() == start && result.stdout.is_empty()))
            && (expected != "Unsupported" || calls.reads == 0);
        failures += u32::from(!valid);
        writeln!(
            io::stdout(),
            "{name}: {} {} {:?} nano/zig commits {}/{} {:?}",
            if !valid {
                "FAIL"
            } else if gap {
                "gap"
            } else {
                "pass"
            },
            result.status,
            result.calls,
            nano.version() - start,
            zig.version() - start,
            String::from_utf8_lossy(&result.stdout)
        )?;
    }
    assert_eq!(failures, 0);
    Ok(())
}
