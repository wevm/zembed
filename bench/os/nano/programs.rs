//! Run tests/sdk/examples/programs.zig on nanocode's workspace worker and its embedded djs.
use djs_embed::{CallId, HostFn, Instance, Snapshot, Source, Step, Value};
use nanocode_shell::{HostInfo, Identity, Limits, NoCommands};
use nanocode_sync::block_on;
use nanocode_sys::libc;
use nanocode_workspace::{Command, Config, Ended, Platform, Workspace};
use nanocode_workspace_fs::{Caps, MemStore, WorkspaceFs};
use std::rc::Rc;
use std::sync::Arc;
use std::time::{Duration, Instant};

// RustPython requires its thread meter for a finite memory budget.
#[global_allocator]
static HEAP: nanocode_python::Metered<std::alloc::System> =
    nanocode_python::Metered(std::alloc::System);

// Nano leaves memory to the embedder. Use its shellmemory.rs cap for both runtimes.
const MEMORY: u64 = 64 << 20;
const CALCULATE: u32 = 1;
const READ: u32 = 2;
const TEXT: u32 = 3;
const JS: &str = "const tools = {calculate, read};
async function run() { text(await tools.calculate() + '/' + await tools.read()) }";
const PIPELINE: &str = "jq -r '.[]' < input.json | sort -n > numbers";
const PYTHON: &str = r#"python3 -c "total = sum(map(int, open('numbers').read().splitlines()))
with open('log', 'a') as f:
    f.write(str(total))""#;

// Follow bin/nanocode-sim/src/workspacestack.rs with a private store and the platform clock.
fn workspace() -> Workspace {
    let files = Workspace::start(Config {
        files: Arc::new(|| {
            let caps = Caps {
                file_bytes: 1 << 16,
                workspace_bytes: 1 << 20,
                paths: 256,
                ops: 256,
                path_bytes: 256,
            };
            let fs = WorkspaceFs::open(Arc::new(MemStore::new()), "os", caps, Rc::new(Platform));
            Rc::new(block_on(fs).unwrap())
        }),
        machine: Arc::new(|| Rc::new(Platform)),
        fetch: None,
        credentials: None,
        commands: Arc::new(|| {
            let budget = nanocode_python::Budget {
                steps: 1 << 24,
                time: Duration::from_secs(60),
                memory: Some(MEMORY),
                sleep: Duration::ZERO,
                depth: 64,
            };
            Rc::new(nanocode_python::Command::new(budget, Rc::new(NoCommands)))
        }),
        identity: Identity {
            info: HostInfo::default(),
            pid: 1,
            user: b"user".to_vec(),
            group: b"user".to_vec(),
            home: b"/work".to_vec(),
        },
        // The shell has no default Limits. Use crates/core/shell/src/file.rs and psh's depth.
        limits: Limits {
            fuel: 10_000_000,
            output: 1 << 20,
            file: 1 << 20,
            operations: 100_000,
            depth: nanocode_shell::DEFAULT_DEPTH,
            memory: MEMORY,
        },
        env: vec![],
        without: vec![],
        strict: false,
        git: false,
        slice: 4096,
    })
    .unwrap();
    block_on(files.write(b"/work/input.json", b"[31,11]")).unwrap();
    files
}

fn shell(files: &Workspace, script: &str) -> Vec<u8> {
    let finished = block_on(files.run(Command {
        script: script.into(),
        cwd: b"/work".to_vec(),
        env: vec![],
        stdin: None,
        timeout: None,
    }))
    .unwrap();
    let ran = finished.ran;
    assert!(!finished.timed_out);
    assert!(!ran.truncated);
    assert_eq!(ran.ended, Ended::Exited(0), "{script}: {ran:?}");
    assert!(ran.stderr.is_empty(), "{script}: {ran:?}");
    ran.stdout
}

fn wait(vm: &mut Instance, tool: u32) -> CallId {
    let Step::Wait(ids) = vm.step().unwrap() else {
        panic!("expected a djs wait for tool {tool}");
    };
    assert_eq!(ids.len(), 1);
    let call = vm.host_call(ids[0]).unwrap();
    assert_eq!(call.fn_id(), tool);
    assert!(call.is_empty());
    ids[0]
}

struct ResultRow {
    resume_ns: u128,
    snapshot_bytes: u64,
    answer: String,
}

fn turn(files: &Workspace, image: &Snapshot) -> ResultRow {
    let mut vm = image.instantiate(Default::default()).unwrap();
    vm.start("run", &[]).unwrap();
    let first = wait(&mut vm, CALCULATE);
    let bytes = vm.park().unwrap().0.to_bytes();
    assert!(!bytes.is_empty());

    assert!(shell(files, PIPELINE).is_empty());
    let numbers = block_on(files.read(b"/work/numbers")).unwrap().unwrap();
    assert_eq!(numbers, b"11\n31\n");
    assert!(shell(files, PYTHON).is_empty());
    let receipt = shell(files, "cat log");
    assert_eq!(receipt, b"42");
    assert!(shell(files, "printf B >> log").is_empty());

    let start = Instant::now();
    let mut vm = image.parked(&bytes, Default::default()).unwrap();
    assert_eq!(vm.host_call(first).unwrap().fn_id(), CALCULATE);
    assert!(
        vm.resolve_json(first, str::from_utf8(&receipt).unwrap())
            .unwrap()
    );
    let read = wait(&mut vm, READ);
    let current = block_on(files.read(b"/work/log")).unwrap().unwrap();
    assert_eq!(current, b"42B");
    vm.resolve(read, Ok(Value::Str(str::from_utf8(&current).unwrap())))
        .unwrap();
    let Step::HostCall(id) = vm.step().unwrap() else {
        panic!("expected text");
    };
    let call = vm.host_call(id).unwrap();
    assert_eq!(call.fn_id(), TEXT);
    assert_eq!(call.len(), 1);
    let answer = call.arg(0).as_str().unwrap().into_owned();
    call.reply(Ok(Value::Undefined)).unwrap();
    assert!(matches!(vm.step().unwrap(), Step::Done));
    assert_eq!(answer, "42/42B");
    let resume_ns = start.elapsed().as_nanos();
    ResultRow {
        resume_ns,
        snapshot_bytes: bytes.len() as u64,
        answer,
    }
}

fn usage() -> (i64, i64) {
    let mut ru = libc::rusage::default();
    // SAFETY: The output pointer names an initialized, writable rusage for the whole call.
    assert_eq!(unsafe { libc::getrusage(libc::RUSAGE_SELF, &mut ru) }, 0);
    let seconds = ru.ru_utime.tv_sec + ru.ru_stime.tv_sec;
    let micros = ru.ru_utime.tv_usec + ru.ru_stime.tv_usec;
    (seconds * 1_000_000_000 + micros * 1000, ru.ru_maxrss * 1024)
}

fn main() {
    let mut args = std::env::args().skip(1);
    let count: u32 = args.next().expect("expected fleet size").parse().unwrap();
    assert!(matches!(count, 1 | 10 | 50));
    assert!(args.next().is_none());
    let mut fleet = Vec::new();
    let image = std::cell::OnceCell::new();
    for cold in [true, false] {
        let before = usage().0;
        let start = Instant::now();
        let image = image.get_or_init(|| {
            Snapshot::builder()
                .host_fn(HostFn::asynchronous(CALCULATE, "calculate"))
                .host_fn(HostFn::asynchronous(READ, "read"))
                .host_fn(HostFn::sync(TEXT, "text"))
                .source(Source::script("programs.js", JS))
                .build()
                .unwrap()
        });
        if cold {
            fleet.extend((0..count).map(|_| workspace()));
        }
        let mut resume = 0;
        let mut snapshots = 0;
        let mut answer = String::new();
        for files in &fleet {
            if !cold {
                block_on(files.write(b"/work/log", b"")).unwrap();
            }
            let row = turn(files, image);
            resume += row.resume_ns;
            snapshots += row.snapshot_bytes;
            answer = row.answer;
        }
        let wall = start.elapsed().as_nanos();
        let (after, peak) = usage();
        println!(
            "{wall},{},{resume},{peak},{snapshots},{answer}",
            after - before
        );
    }
}
