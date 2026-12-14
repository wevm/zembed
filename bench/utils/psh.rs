//! Measure direct registry calls on nano 3bd6e6f9 with the stdin rows from main.zig.
//! Only the engine constructs `UtilCtx`. One untimed shell dispatch lends it to the loop.

use nanocode_sys::unix::thread_cpu_time;
use psh_engine::testhost::TestHost;
use psh_engine::util::{Mode, UtilCtx, UtilEntry, UtilFn, UtilPolicy};
use psh_engine::{HostFile, Script, Shell, ShellConfig, Step};
use std::cell::RefCell;
use std::hint::black_box;
use std::io::{self, Cursor, Read, Write};
use std::num::NonZeroU64;
use std::rc::Rc;
use std::sync::OnceLock;
use std::task::{Context, Poll};
use std::time::Instant;

static CALLS: OnceLock<NonZeroU64> = OnceLock::new();

// HostFile callbacks and the utility future share the shell's single thread.
thread_local! {
    static INPUT: RefCell<Cursor<Vec<u8>>> = RefCell::default();
    static OUT: RefCell<Vec<u8>> = RefCell::default();
    static ERR: RefCell<Vec<u8>> = RefCell::default();
}

enum Stream {
    Input,
    Output,
    Error,
}

impl HostFile for Stream {
    fn poll_read(&self, _: &mut Context<'_>, buf: &mut [u8]) -> Poll<io::Result<usize>> {
        assert!(matches!(self, Self::Input));
        Poll::Ready(INPUT.with_borrow_mut(|input| input.read(buf)))
    }

    fn poll_write(&self, _: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        assert!(!matches!(self, Self::Input));
        let stream = if matches!(self, Self::Output) {
            &OUT
        } else {
            &ERR
        };
        Poll::Ready(stream.with_borrow_mut(|bytes| bytes.write(buf)))
    }
}

fn prepare(label: &str) -> Vec<u8> {
    let mut sorted = Vec::new();
    let mut rows = [[0_u8; 16]; 1024];
    for i in 0..rows.len() {
        let row = format!("{i:015}\n");
        sorted.extend_from_slice(row.as_bytes());
        rows[i * 613 % 1024].copy_from_slice(row.as_bytes());
    }
    let input = rows.concat();
    assert_eq!(input.len(), 16384);
    assert_eq!(sorted.len(), input.len());
    let expected = match label {
        "sort" => sorted,
        "head" => rows.iter().take(10).flatten().copied().collect(),
        "tail" => rows.iter().skip(1024 - 10).flatten().copied().collect(),
        "wc" | "grep" => b"1024\n".to_vec(),
        "cat" | "uniq" => input.clone(),
        _ => unreachable!(),
    };
    INPUT.set(Cursor::new(input));
    expected
}

async fn call(ctx: &mut UtilCtx<'_>, argv: &[Vec<u8>], run: UtilFn) -> io::Result<()> {
    INPUT.with_borrow_mut(|input| input.set_position(0));
    OUT.with_borrow_mut(Vec::clear);
    ERR.with_borrow_mut(Vec::clear);
    let status = run(ctx, argv).await;
    ctx.flush().await?;
    assert_eq!(status, 0);
    ERR.with_borrow(|err| assert_eq!(black_box(err.as_slice()), []));
    OUT.with_borrow(|out| {
        black_box(out.as_slice());
    });
    Ok(())
}

async fn measure(ctx: &mut UtilCtx<'_>, argv: &[Vec<u8>]) -> io::Result<()> {
    let label = ctx.name().to_owned();
    let Some(entry) = psh_utils::REGISTRY
        .iter()
        .find(|e| e.names.contains(&label.as_str()))
    else {
        return Err(io::ErrorKind::NotFound.into());
    };
    let Some(&calls) = CALLS.get() else {
        return Err(io::ErrorKind::InvalidInput.into());
    };
    assert_eq!(argv.first().map(Vec::as_slice), Some(label.as_bytes()));
    let expected = prepare(&label);
    call(ctx, argv, entry.run).await?;
    OUT.with_borrow(|out| assert_eq!(out, &expected));

    let cpu = thread_cpu_time()?;
    let start = Instant::now();
    for _ in 0..calls.get() {
        call(ctx, argv, entry.run).await?;
    }
    let wall = start.elapsed();
    let cpu = thread_cpu_time()?
        .checked_sub(cpu)
        .ok_or_else(|| io::Error::other("CPU clock went backwards"))?;
    let count = u128::from(calls.get());
    writeln!(
        io::stdout(),
        "{label} {} {}",
        wall.as_nanos() / count,
        cpu.as_nanos() / count
    )
}

fn main() -> io::Result<()> {
    static DRIVER: UtilEntry = UtilEntry {
        names: &["sort", "head", "wc", "cat", "grep", "tail", "uniq"],
        mode: Mode::Always,
        destructive: false,
        run: |ctx, argv| {
            Box::pin(async move {
                match measure(ctx, argv).await {
                    Ok(()) => 0,
                    Err(error) => {
                        let _ = writeln!(io::stderr(), "{error}");
                        1
                    }
                }
            })
        },
    };
    let args: Vec<_> = std::env::args().skip(1).collect();
    let [label, count] = args.as_slice() else {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "usage: psh LABEL CALLS",
        ));
    };
    if !DRIVER.names.contains(&label.as_str()) {
        return Err(io::ErrorKind::InvalidInput.into());
    }
    let count = count
        .parse()
        .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
    assert!(CALLS.set(count).is_ok());
    let command = match label.as_str() {
        "wc" => "wc -l",
        "grep" => "grep -c 0000",
        other => other,
    };
    let mut config = ShellConfig::new(Rc::new(TestHost::new()));
    config.stdin = Some(Rc::new(Stream::Input));
    config.stdout = Some(Rc::new(Stream::Output));
    config.stderr = Some(Rc::new(Stream::Error));
    config.utilities = UtilPolicy {
        entries: std::slice::from_ref(&DRIVER),
        sandbox: true,
        ..UtilPolicy::default()
    };
    let mut shell = Shell::new(config);
    shell.start(Script::command(command));
    loop {
        match shell.step(u32::MAX) {
            Step::Done(0) => return Ok(()),
            Step::Yield => {}
            _ => return Err(io::Error::other("psh driver failed")),
        }
    }
}
