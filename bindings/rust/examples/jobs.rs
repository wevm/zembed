//! Run direct utilities and a trusted command without a shell script or host process.
use std::io::{self, Write};
use zembed::{
    Os,
    os::{
        self,
        jobs::{Action, Options, Status},
    },
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    // The shell registration supplies utilities without granting direct filesystem access.
    let tools = Os::create_lite(
        os::Create::default()
            .programs(vec![os::sh()])
            .files(vec![("/work/list".into(), b"b\na\n".to_vec())]),
    )?;
    let sorted = tools.command.exec(Options {
        name: "sort",
        args: &["/work/list"],
        ..Options::default()
    })?;
    assert_eq!(sorted.status, Status::Exited(0));
    assert_eq!(sorted.stdout, b"a\nb\n");

    // Each command uses the same private volume under /work.
    for (name, args, stdout) in [
        ("mv", ["list", "items"].as_slice(), b"".as_slice()),
        ("ls", &[], b"items\n"),
        ("rm", &["-f", "items"], b""),
    ] {
        let result = tools.command.exec(Options {
            name,
            args,
            ..Options::default()
        })?;
        assert_eq!(result.status, Status::Exited(0));
        assert_eq!(result.stdout, stdout);
    }
    processes()?;

    let os = Os::create_lite(
        os::Create::default().programs(vec![os::command("emit", |ctx| {
            assert_eq!(ctx.args, ["a | b"]);
            if ctx.initial {
                Action::Stdout(vec![0xff, 0, 0x41])
            } else if ctx.count == 3 {
                Action::Stderr(b"note".to_vec())
            } else {
                Action::Exit(7)
            }
        })]),
    )?;
    let denied = os.scope(os::Scope {
        programs: Some(vec![]),
        ..os::Scope::default()
    })?;
    assert!(matches!(
        denied.command.spawn(Options {
            name: "emit",
            ..Options::default()
        }),
        Err(os::HostError::Denied)
    ));
    let mut job = os.command.spawn(Options {
        name: "emit",
        args: &["a | b"],
        ..Options::default()
    })?;
    let result = job.wait()?;
    let Status::Exited(code) = result.status else {
        return Err("command failed".into());
    };
    assert_eq!(code, 7);
    assert_eq!(result.stdout, [0xff, 0, 0x41]);
    assert_eq!(result.stderr, b"note");
    assert_eq!(result.fuel, 3);
    writeln!(
        io::stdout(),
        "{} bytes, stderr: {}, exit: {code}",
        result.stdout.len(),
        String::from_utf8_lossy(&result.stderr)
    )?;
    Ok(())
}

fn processes() -> Result<(), Box<dyn std::error::Error>> {
    let tools = Os::create_lite(os::Create {
        programs: vec![os::sh()],
        permissions: Some(os::files::Permissions {
            clock: true,
            ..os::files::Permissions::default()
        }),
        limits: os::Limits {
            io_bytes: Some(4096),
            output_bytes: Some(4),
            timer_ms: Some(1000),
            ..os::Limits::default()
        },
        ..os::Create::default()
    })?;
    let yes = tools.command.exec(Options {
        name: "yes",
        ..Options::default()
    })?;
    assert_eq!(yes.status, Status::Limited);
    assert!(yes.truncated);
    assert_eq!(yes.stdout, b"y\ny\n");

    let lines = tools.command.exec(Options {
        name: "xargs",
        args: &["-n", "1", "echo"],
        stdin: b"a b",
        ..Options::default()
    })?;
    assert_eq!(lines.status, Status::Exited(0));
    assert_eq!(lines.stdout, b"a\nb\n");

    // Even empty input cannot bypass admission of the implicit echo child.
    let restricted = tools.scope(os::Scope {
        programs: Some(vec!["xargs".into()]),
        ..os::Scope::default()
    })?;
    assert!(matches!(
        restricted.command.spawn(Options {
            name: "xargs",
            args: &["-r"],
            ..Options::default()
        }),
        Err(os::HostError::Denied)
    ));

    for (name, args, code) in [
        ("sleep", &["0"][..], 0),
        ("timeout", &[".001", "sleep", "1"], 124),
        ("gtimeout", &["0", "true"], 0),
    ] {
        let timed = tools.command.exec(Options {
            name,
            args,
            ..Options::default()
        });
        // Bare Wasm has no clock. Only the zero sleep can run without one.
        if cfg!(all(target_arch = "wasm32", target_os = "unknown")) && name != "sleep" {
            assert_eq!(timed, Err(os::HostError::Denied));
        } else {
            assert_eq!(timed?.status, Status::Exited(code));
        }
    }
    io::stdout().write_all(&yes.stdout)?;
    io::stdout().write_all(&lines.stdout)?;
    Ok(())
}
