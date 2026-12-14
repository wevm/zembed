//! Run embedded programs against the manual and automatic Rust hosts.
use std::{
    future::{Future, pending, poll_fn},
    pin::pin,
    sync::Arc,
    task::{Context, Poll, Wake, Waker},
    thread,
    time::{Duration, Instant},
};
use zembed::{
    Call, Error, Event, ExecOptions, ExecResult, Language, Limits, Os, Output, SessionOptions,
    SpawnOptions, State, Status, TurnLimits, TurnOptions, json, os,
};

#[path = "../examples/mounts/worker.rs"]
mod mounted;

#[test]
fn mount_grants_no_guest_tools() -> Result<(), os::HostError> {
    use os::mount::{Grants, Mount, Worker};
    let worker = Arc::new(mounted::Workspace::default());
    let os = Os::create(os::Create {
        mount: Some(Mount {
            binding: worker.binding(),
            grants: Grants {
                read: true,
                write: true,
                max_bytes: 16,
            },
            worker,
        }),
        ..Default::default()
    })?;
    for name in ["mount", "fetch", "env", "exec"] {
        let source = format!("await tools.{name}('/w/log')");
        assert_eq!(
            wait(os.js.exec(source.as_str()))?.status,
            os::Outcome::Failed(os::Reason::PermissionDenied)
        );
    }
    Ok(())
}

#[test]
fn machine_program_defaults() -> Result<(), os::HostError> {
    for owner in [
        Os::new()?,
        Os::with_program(os::fs())?,
        Os::with_program(os::javascript([].into()))?,
    ] {
        assert_eq!(owner.capabilities().languages, ["js"]);
        assert_eq!(owner.capabilities().host_tools, Vec::<String>::new());
        assert_eq!(
            wait(owner.js.exec("text(42)"))?.output,
            [Output::Text("42".into())]
        );
        owner
            .fs
            .write_file(b"log", b"private", os::files::Mode::Create)?;
        assert_eq!(owner.fs.read_file(b"log", None)?, b"private");
    }
    let empty = Os::create_lite(os::Create::default())?;
    assert_eq!(empty.capabilities().languages, Vec::<String>::new());
    assert_eq!(empty.fs.read_file(b"log", None), Err(os::HostError::Denied));
    Ok(())
}

#[test]
fn shell_registration() -> Result<(), os::HostError> {
    use os::HostError::{Denied, Unsupported};
    assert_eq!(Os::new()?.sh.inspect("echo A"), Err(Denied));
    assert!(matches!(
        Os::create_lite(os::Create::default().programs(vec![os::sh(), os::sh()])),
        Err(Unsupported)
    ));
    let os = Os::create_lite(os::Create::default().programs(vec![os::sh()]))?;
    assert_eq!(os.capabilities().languages, ["sh"]);
    assert!(matches!(os.js.spawn("text(1)"), Err(Error::Denied)));
    assert_eq!(wait(os.js.exec("text(1)")), Err(Denied));
    assert_eq!(os.sh.exec("printf A")?.stdout, b"A");
    assert_eq!(
        os.sh.exec("env; exit 7")?,
        os::shell::Output {
            stdout: vec![],
            stderr: vec![],
            exit_code: 7,
        }
    );
    assert_eq!(os.sh.exec("printf A >> log"), Err(Denied));
    let view = os.scope(os::Scope::default())?;
    os.close();
    assert_eq!(view.sh.exec("printf A"), Err(os::HostError::Closed));
    Ok(())
}

#[test]
fn shell_inspection() -> Result<(), os::HostError> {
    use os::shell::{Inspection, Reason, Source};
    let os = Os::with_program(os::sh())?;
    assert_eq!(os.capabilities().languages, ["js", "sh"]);
    os.fs.append_file(b"log", b"before")?;
    let source = "printf A >> log; cargo build";
    assert_eq!(
        os.sh.inspect(Source { source })?,
        Inspection {
            commands: vec!["printf".into(), "cargo".into()],
            missing: vec!["cargo".into()],
            reasons: vec![Reason {
                code: "missing".into(),
                offset: 17,
            }],
            supported: false,
        }
    );
    assert_eq!(os.fs.read_file(b"log", None)?, b"before");
    for source in [
        "echo \"$(cargo build)\"",
        "timeout 5 cargo build",
        "sh -c 'cargo build'",
    ] {
        let result = os.sh.inspect(source)?;
        assert_eq!(result.missing, ["cargo"]);
        assert!(!result.supported);
    }
    assert_eq!(os.sh.inspect("echo \0"), Err(os::HostError::InvalidText));
    assert_eq!(os.sh.inspect("echo '"), Err(os::HostError::Syntax));
    assert_eq!(os.sh.exec(source), Err(os::HostError::Unsupported));
    assert_eq!(os.fs.read_file(b"log", None)?, b"before");
    Ok(())
}

#[test]
fn shell_scopes() -> Result<(), os::HostError> {
    use os::HostError::{Denied, Limit};
    let os = Os::with_program(os::sh())?;
    assert!(matches!(
        os.scope(os::Scope {
            programs: Some(vec!["sh".into(), "cargo".into()]),
            ..Default::default()
        }),
        Err(Denied)
    ));
    let view = os.scope(os::Scope {
        programs: Some(vec!["sh".into(), "printf".into()]),
        ..Default::default()
    })?;
    let child = view.scope(os::Scope::default().tools(vec![]))?;
    assert_eq!(child.sh.exec("printf A")?.stdout, b"A");
    assert_eq!(child.sh.exec("printf A > log"), Err(Denied));
    assert_eq!(child.sh.exec("cat"), Err(Denied));
    assert!(matches!(
        child.scope(os::Scope {
            programs: Some(vec!["sh".into(), "cat".into()]),
            ..Default::default()
        }),
        Err(Denied)
    ));
    let bare = child.scope(os::Scope {
        programs: Some(vec!["sh".into()]),
        ..Default::default()
    })?;
    assert_eq!(
        bare.sh.inspect("printf A")?,
        os::shell::Inspection {
            commands: vec!["printf".into()],
            missing: vec![],
            reasons: vec![os::shell::Reason {
                code: "denied".into(),
                offset: 0,
            }],
            supported: false,
        }
    );
    assert_eq!(bare.sh.exec("printf A"), Err(Denied));
    let disabled = os.scope(os::Scope {
        programs: Some(vec!["js".into()]),
        ..Default::default()
    })?;
    assert_eq!(disabled.sh.inspect("echo A"), Err(Denied));
    let tiny = os.scope(os::Scope::default().fuel(1))?;
    assert_eq!(tiny.sh.exec("printf hi"), Err(Limit));
    Ok(())
}

#[test]
fn python_registration_and_scopes() -> Result<(), os::HostError> {
    use os::{HostError, python::Command};
    assert_eq!(Os::new()?.py().exec("print(1)"), Err(HostError::Denied));
    assert!(matches!(
        Os::with_program(os::command("py", |_| os::jobs::Action::Fail)),
        Err(HostError::Unsupported)
    ));
    assert!(matches!(
        Os::create_lite(os::Create::default().programs(vec![os::python(), os::python()])),
        Err(HostError::Unsupported)
    ));
    let os = Os::create_lite(os::Create::default().programs(vec![os::python()]))?;
    assert_eq!(os.capabilities().languages, ["py"]);
    assert_eq!(os.capabilities().host_tools, Vec::<String>::new());
    assert!(matches!(os.js.spawn("text(1)"), Err(Error::Denied)));
    assert_eq!(wait(os.js.exec("text(1)")), Err(HostError::Denied));
    assert_eq!(os.fs.read_file(b"log", None), Err(HostError::Denied));
    assert_eq!(
        os.py().exec(
            "try:\n    open('Cargo.toml').read()\nexcept PermissionError:\n    print('denied')"
        )?,
        os::python::Output {
            stdout: "denied\n".into(),
            stderr: String::new(),
            code: 0
        }
    );
    let disabled = os.scope(os::Scope {
        programs: Some(vec![]),
        ..Default::default()
    })?;
    assert_eq!(disabled.py().exec("print(1)"), Err(HostError::Denied));
    assert!(matches!(
        disabled.scope(os::Scope {
            programs: Some(vec!["py".into()]),
            ..Default::default()
        }),
        Err(HostError::Denied)
    ));
    let view = os.scope(os::Scope::default().fuel(100_000))?;
    assert_eq!(
        view.py().command(Command {
            argv: &["/usr/bin/python3", "-c", "print(1)"],
            ..Default::default()
        }),
        Err(HostError::Unsupported)
    );
    for fuel in [0, 100_001] {
        assert_eq!(
            view.py().command(Command {
                argv: &["python3", "-c", "print(1)"],
                fuel: Some(fuel),
                ..Default::default()
            }),
            Err(HostError::Limit)
        );
    }
    assert_eq!(
        view.py().exec("é".repeat(128 << 10).as_str()),
        Err(HostError::Limit)
    );
    os.close();
    assert_eq!(view.py().exec("print(1)"), Err(HostError::Closed));
    Ok(())
}

#[test]
fn shell_pipeline() -> Result<(), os::HostError> {
    let os = Os::with_program(os::sh())?;
    let view = os.scope(os::Scope {
        programs: Some(["fs", "sh", "cat", "printf"].map(String::from).into()),
        ..Default::default()
    })?;
    let source = "printf 'A\\0B' | cat > log; printf C > other | cat";
    assert!(view.sh.inspect(source)?.supported);
    assert_eq!(
        view.sh.exec(source)?,
        os::shell::Output {
            stdout: vec![],
            stderr: vec![],
            exit_code: 0,
        }
    );
    assert_eq!(os.fs.read_file(b"log", None)?, b"A\0B");
    assert_eq!(os.fs.read_file(b"other", None)?, b"C");
    Ok(())
}

#[test]
fn python_enforces_fuel() -> Result<(), os::HostError> {
    use os::python::{Exec, Output};
    let os = Os::with_program(os::python())?;
    let source = "print(42)";
    let small = os.scope(os::Scope {
        limits: os::Limits {
            memory_bytes: Some((5 << 20) - 1),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(small.py().exec(source), Err(os::HostError::Limit));
    let exact = os.scope(os::Scope {
        limits: os::Limits {
            memory_bytes: Some(5 << 20),
            ..Default::default()
        },
        ..Default::default()
    })?;
    let limited = Output {
        stdout: String::new(),
        stderr: "LimitExceeded\n".into(),
        code: 1,
    };
    let view = os.scope(os::Scope::default().fuel(1))?;
    assert_eq!(view.py().exec(source)?, limited);
    assert_eq!(
        os.py().exec(Exec {
            source,
            fuel: Some(1),
            ..Default::default()
        })?,
        limited
    );
    assert_eq!(
        exact.py().exec(source)?,
        Output {
            stdout: "42\n".into(),
            stderr: String::new(),
            code: 0,
        }
    );
    Ok(())
}

#[test]
fn shell_private_files() -> Result<(), os::HostError> {
    use os::{HostError::Denied, files::Permissions, shell::Output};
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::fs(), os::sh()])
            .files(vec![("/work/src/log".into(), b"before".to_vec())]),
    )?;
    let view = os.scope(os::Scope {
        cwd: Some("/work/src".into()),
        permissions: Some(Permissions {
            read: vec!["/work/other".into(), "/work/src/log".into()],
            write: vec!["/work/src/log".into()],
        }),
        ..Default::default()
    })?;
    let file = view.fs.read_text("log", None)?.file;
    let output = view.sh.exec("printf A >> log; cat log")?;
    assert_eq!(os.fs.read_file(b"src/log", None)?, b"beforeA");
    assert_eq!(
        view.fs.edit(&file, "before", "B", false)?,
        os::files::Commit::Conflict
    );
    assert_eq!(
        output,
        Output {
            stdout: b"beforeA".to_vec(),
            stderr: vec![],
            exit_code: 0,
        }
    );
    assert_eq!(view.sh.exec("printf X > other"), Err(Denied));
    assert_eq!(view.sh.exec("cat Cargo.toml"), Err(Denied));
    assert_eq!(os.sh.exec("cat /etc/hosts"), Err(Denied));
    assert_eq!(
        os.sh.exec("/bin/echo host"),
        Err(os::HostError::Unsupported)
    );
    Ok(())
}

#[test]
fn python_commands_and_packages() -> Result<(), os::HostError> {
    use os::python::{Command, Exec, Output};
    let os = Os::with_program(os::python())?;
    assert_eq!(os.capabilities().languages, ["js", "py"]);
    let source = "import sys\nprint(sys.argv[1])\nprint(input(), file=sys.stderr)\nsys.exit(7)";
    let expected = Output {
        stdout: "two words\n".into(),
        stderr: "diagnostic\n".into(),
        code: 7,
    };
    assert_eq!(
        os.py().exec(Exec {
            source,
            args: &["two words"],
            stdin: "diagnostic\n",
            ..Default::default()
        })?,
        expected
    );
    for name in ["python", "python3"] {
        assert_eq!(
            os.py().command(Command {
                argv: &[name, "-c", source, "two words"],
                stdin: "diagnostic\n",
                ..Default::default()
            })?,
            expected
        );
    }
    let dot = "import numpy\nprint(numpy.dot([2, 5], [6, 6]))";
    let result = Output {
        stdout: "42\n".into(),
        stderr: String::new(),
        code: 0,
    };
    assert_eq!(
        os.py().exec(Exec {
            source: dot,
            packages: &["numpy"],
            ..Default::default()
        })?,
        result
    );
    assert_eq!(
        os.py().command(Command {
            argv: &["python", "-c", dot],
            packages: &["numpy"],
            ..Default::default()
        })?,
        result
    );
    assert_eq!(
        os.py().exec("import numpy")?,
        Output {
            stdout: String::new(),
            stderr: "ModuleNotFoundError\n".into(),
            code: 1
        }
    );
    Ok(())
}

#[test]
fn python_private_files() -> Result<(), os::HostError> {
    use os::python::Output;
    let os = Os::create(
        os::Create::default()
            .programs(vec![os::python()])
            .files(vec![
                ("/work/sub/in".into(), b"21".to_vec()),
                ("/work/sub/out".into(), b"old".to_vec()),
            ]),
    )?;
    let view = os.scope(os::Scope {
        cwd: Some("/work/sub".into()),
        programs: Some(vec!["fs".into(), "py".into()]),
        permissions: Some(os::files::Permissions {
            read: vec!["/work/sub/in".into()],
            write: vec!["/work/sub/out".into()],
        }),
        ..Default::default()
    })?;
    assert_eq!(view.capabilities().languages, ["py"]);
    let source = "open('out', 'w').write(open('in').read())
open('out', 'a').write('!')
try:
    print(open('out').read())
except PermissionError:
    print('no read')
try:
    open('in', 'w').write('unsafe')
except PermissionError:
    print('no write')";
    assert_eq!(
        view.py().exec(source)?,
        Output {
            stdout: "no read\nno write\n".into(),
            stderr: String::new(),
            code: 0
        }
    );
    assert_eq!(os.fs.read_file(b"sub/out", None)?, b"21!");
    assert_eq!(os.fs.read_file(b"sub/in", None)?, b"21");
    let bare = view.scope(os::Scope {
        programs: Some(vec!["py".into()]),
        ..Default::default()
    })?;
    assert_eq!(wait(bare.js.exec("text(1)")), Err(os::HostError::Denied));
    assert_eq!(
        bare.py().exec("open('in').read()")?,
        Output {
            stdout: String::new(),
            stderr: "PermissionError\n".into(),
            code: 1
        }
    );
    Ok(())
}

#[test]
fn python_and_shell_share_scoped_files() -> Result<(), os::HostError> {
    use os::{HostError::Denied, files::Permissions, python::Command};
    let os = Os::create(
        os::Create::default()
            .programs(vec![os::sh(), os::python()])
            .files(vec![("/work/sub/other".into(), b"original".to_vec())]),
    )?;
    assert_eq!(os.capabilities().languages, ["js", "py", "sh"]);
    let view = os.scope(os::Scope {
        cwd: Some("/work/sub".into()),
        programs: Some(["fs", "py", "sh", "cat", "printf"].map(String::from).into()),
        permissions: Some(Permissions {
            read: vec!["/work/sub/log".into()],
            write: vec!["/work/sub/log".into()],
        }),
        ..Default::default()
    })?;
    assert_eq!(view.capabilities().languages, ["py", "sh"]);
    assert_eq!(
        view.py().exec("open('log', 'w').write('A')")?,
        os::python::Output {
            stdout: String::new(),
            stderr: String::new(),
            code: 0,
        }
    );
    assert_eq!(
        view.sh.exec("cat log; printf B >> log")?,
        os::shell::Output {
            stdout: b"A".to_vec(),
            stderr: vec![],
            exit_code: 0,
        }
    );
    assert_eq!(
        view.py().command(Command {
            argv: &["python", "-c", "print(open('log').read())"],
            ..Default::default()
        })?,
        os::python::Output {
            stdout: "AB\n".into(),
            stderr: String::new(),
            code: 0,
        }
    );
    assert_eq!(view.sh.exec("cat other"), Err(Denied));
    assert_eq!(view.sh.exec("printf X > other"), Err(Denied));
    for source in ["open('other').read()", "open('other', 'w').write('X')"] {
        assert_eq!(
            view.py().exec(source)?,
            os::python::Output {
                stdout: String::new(),
                stderr: "PermissionError\n".into(),
                code: 1,
            }
        );
    }
    assert_eq!(os.fs.read_file(b"sub/other", None)?, b"original");
    Ok(())
}

#[test]
fn python_rejects_files_from_another_scope() -> Result<(), os::HostError> {
    let os = Os::with_program(os::python())?;
    let mut view = os.scope(os::Scope {
        permissions: Some(os::files::Permissions::default()),
        ..Default::default()
    })?;
    view.fs = os.scope(os::Scope::default())?.fs;
    assert_eq!(
        view.py().exec("open('other', 'w').write('X')"),
        Err(os::HostError::Denied)
    );
    assert!(matches!(
        view.scope(os::Scope::default()),
        Err(os::HostError::Denied)
    ));
    assert_eq!(
        os.fs.read_file(b"other", None),
        Err(os::HostError::NotFound)
    );
    Ok(())
}

#[test]
fn private_volume_transcript() -> Result<(), os::HostError> {
    use os::files::{Commit, Permissions, Target};
    let os = Os::create_lite(os::Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    assert_eq!(os.capabilities().languages, Vec::<String>::new());
    assert!(matches!(os.js.spawn("text(1)"), Err(Error::Denied)));
    let reader = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let first = reader
        .scope(os::Scope::default())?
        .fs
        .read_text("log", None)?;
    assert_eq!(first.text, "A");
    assert_eq!(
        reader.fs.edit(&first.file, "A", "X", false),
        Err(os::HostError::Denied)
    );
    assert_eq!(
        reader.fs.append_file(b"log", b"B"),
        Err(os::HostError::Denied)
    );
    let bare = reader.scope(os::Scope {
        permissions: Some(Permissions::default()),
        ..Default::default()
    })?;
    assert_eq!(bare.fs.read_text("log", None), Err(os::HostError::Denied));
    assert!(matches!(
        reader.scope(os::Scope {
            permissions: Some(Permissions {
                write: vec!["/work".into()],
                ..Default::default()
            }),
            ..Default::default()
        }),
        Err(os::HostError::Denied)
    ));
    assert_eq!(reader.fs.read_text("log", None)?, first);
    let peer = os.scope(os::Scope::default())?;
    assert!(matches!(
        peer.fs.append_file(b"/work/log", b"B")?,
        Commit::Committed { .. }
    ));
    assert_eq!(os.fs.edit(&first.file, "A", "X", false)?, Commit::Conflict);
    let second = reader.fs.read_text("log", None)?;
    assert_eq!(second.text, "AB");
    assert_ne!(first.file.version, second.file.version);
    let fresh = os.fs.edit(&second.file, "A", "X", false)?;
    assert_eq!(reader.fs.read_file(b"log", None)?, b"XB");
    let current = reader.fs.read_text("log", None)?;
    assert!(current.file.whole);
    assert_eq!(
        fresh,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: current.file.version.clone()
        }
    );
    let reset = os.fs.write_text(Target::File(&current.file), "A")?;
    assert_eq!(os.fs.edit(&first.file, "A", "X", false)?, Commit::Conflict);
    let reverted = reader.fs.read_text("log", None)?;
    assert_eq!(reverted.text, "A");
    assert_eq!(
        reset,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: reverted.file.version
        }
    );
    assert!(matches!(
        os.fs.write_text(Target::Path("lines"), "A\nA")?,
        Commit::Committed { .. }
    ));
    assert_eq!(
        os.fs.write_text(Target::Path("lines"), "B")?,
        Commit::Conflict
    );
    let line = reader.fs.read_text("lines", Some((2, 1)))?;
    assert!(!line.file.whole);
    assert!(!line.truncated);
    assert!(matches!(
        os.fs.edit(&line.file, "A", "X", false)?,
        Commit::Committed { .. }
    ));
    assert_eq!(reader.fs.read_text("lines", None)?.text, "A\nX");
    os.close();
    assert_eq!(reader.fs.read_text("log", None), Err(os::HostError::Closed));
    Ok(())
}

#[test]
fn fork_publishes_only_the_reviewed_bytes() -> Result<(), os::HostError> {
    use os::files::{Apply, Entry, Mode};
    let os = Os::new()?;
    os.fs.append_file(b"log", b"A")?;
    let branch = os.fork()?;
    let view = branch.scope(os::Scope::default())?;
    assert_eq!(view.fs.read_file(b"log", None)?, b"A");
    view.fs.write_file(b"log", b"X", Mode::Replace)?;
    view.fs.write_file(b"empty", b"", Mode::Create)?;
    let mut changes = branch.diff()?;
    view.fs.write_file(b"log", b"Y", Mode::Replace)?;
    let later = branch.diff()?;
    assert_eq!(
        changes.entries,
        [
            Entry {
                path: b"/work/empty".to_vec(),
                before: None,
                after: Some(vec![]),
            },
            Entry {
                path: b"/work/log".to_vec(),
                before: Some(b"A".to_vec()),
                after: Some(b"X".to_vec()),
            },
        ]
    );
    changes.entries.clear();
    assert_eq!(os.fs.read_file(b"log", None)?, b"A");
    assert_eq!(
        os.fs.read_file(b"empty", None),
        Err(os::HostError::NotFound)
    );
    branch.close();
    assert_eq!(view.fs.read_file(b"log", None), Err(os::HostError::Closed));
    assert!(matches!(branch.diff(), Err(os::HostError::Closed)));
    let result = os.apply(&changes)?;
    let current = os.fs.read_text("log", None)?;
    assert_eq!(
        result,
        Apply::Committed {
            version: current.file.version
        }
    );
    assert_eq!(current.text, "X");
    assert_eq!(os.fs.read_file(b"empty", None)?, b"");
    assert_eq!(os.apply(&later)?, Apply::Conflict);
    Ok(())
}

#[test]
fn fork_checks_owner_and_revision_even_after_a_revert() -> Result<(), os::HostError> {
    use os::files::{Apply, Mode};
    let os = Os::new()?;
    let other = Os::new()?;
    for owner in [&os, &other] {
        owner.fs.append_file(b"log", b"A")?;
    }
    let initial = os.fs.read_text("log", None)?;
    let branch = os.fork()?;
    let empty = branch.diff()?;
    assert_eq!(empty.entries, Vec::<os::files::Entry>::new());
    assert_eq!(
        os.apply(&empty)?,
        Apply::Committed {
            version: initial.file.version.clone()
        }
    );
    assert_eq!(os.fs.read_text("log", None)?, initial);
    branch.fs.append_file(b"log", b"X")?;
    let changes = branch.diff()?;
    assert_eq!(other.apply(&changes)?, Apply::Conflict);
    assert_eq!(other.fs.read_file(b"log", None)?, b"A");
    other.close();
    let bare = Os::create_lite(os::Create::default())?;
    assert_eq!(
        [other.apply(&changes), bare.apply(&changes)],
        [Err(os::HostError::Closed), Err(os::HostError::Denied)]
    );
    os.fs.append_file(b"log", b"B")?;
    os.fs.write_file(b"log", b"A", Mode::Replace)?;
    assert_eq!(os.apply(&changes)?, Apply::Conflict);
    assert_eq!(os.fs.read_file(b"log", None)?, b"A");
    assert_eq!(branch.fs.read_file(b"log", None)?, b"AX");
    Ok(())
}

#[test]
fn fork_rejects_an_oversized_record_without_truncation() -> Result<(), os::HostError> {
    let os = Os::new()?;
    let branch = os.fork()?;
    // File bytes fit exactly, but the record also needs a header, path and lengths.
    let data = vec![0; 16 << 20];
    branch
        .fs
        .write_file(b"large", &data, os::files::Mode::Create)?;
    assert!(matches!(branch.diff(), Err(os::HostError::Limit)));
    branch.close();
    os.fs.write_file(b"large", &data, os::files::Mode::Create)?;
    assert!(matches!(os.fork(), Err(os::HostError::Limit)));
    Ok(())
}

#[test]
fn fork_preserves_scope_ceilings() -> Result<(), os::HostError> {
    let limits = os::Limits {
        fuel: Some(100_000),
        memory_bytes: Some(4 << 20),
        pipe_bytes: Some(32),
        output_bytes: Some(64),
        io_bytes: Some(128),
    };
    let os = Os::create(os::Create {
        limits,
        ..Default::default()
    })?;
    let branch = os.fork()?;
    let scope = |limits| {
        branch.scope(os::Scope {
            limits,
            ..Default::default()
        })
    };
    scope(limits)?;
    for expanded in [
        os::Limits {
            fuel: Some(100_001),
            ..limits
        },
        os::Limits {
            memory_bytes: Some((4 << 20) + 1),
            ..limits
        },
        os::Limits {
            pipe_bytes: Some(33),
            ..limits
        },
        os::Limits {
            output_bytes: Some(65),
            ..limits
        },
        os::Limits {
            io_bytes: Some(129),
            ..limits
        },
    ] {
        assert!(matches!(scope(expanded), Err(os::HostError::Limit)));
    }
    Ok(())
}

#[test]
fn fork_inherits_only_file_rights() -> Result<(), os::HostError> {
    let os = Os::create(os::Create {
        files: vec![("/work/log".into(), b"A".to_vec())],
        permissions: Some(os::files::Permissions {
            read: vec!["/work/log".into()],
            write: vec!["/work/out".into()],
        }),
        programs: vec![
            os::command("copy", |_| os::jobs::Action::Fail),
            os::python(),
            os::sh(),
            os::JavaScriptOptions::default()
                .tool("price", |_, _| async { Ok(json!(21)) })
                .into(),
        ],
        ..Default::default()
    })?;
    assert_eq!(os.capabilities().commands, ["copy"]);
    assert_eq!(os.capabilities().host_tools, ["price"]);
    let branch = os.fork()?;
    assert_eq!(
        branch.capabilities(),
        &os::Capabilities {
            commands: vec![],
            languages: vec![],
            host_tools: vec![]
        }
    );
    assert_eq!(
        wait(branch.js.exec("await tools.price()")),
        Err(os::HostError::Denied)
    );
    assert_eq!(branch.py().exec("print(1)"), Err(os::HostError::Denied));
    assert_eq!(branch.sh.exec("cat log"), Err(os::HostError::Denied));
    assert!(matches!(
        branch.scope(os::Scope::default().tools(vec!["price".into()])),
        Err(os::HostError::Denied)
    ));
    assert_eq!(branch.fs.read_file(b"log", None)?, b"A");
    assert_eq!(
        branch.fs.append_file(b"log", b"X"),
        Err(os::HostError::Denied)
    );
    branch.fs.append_file(b"out", b"secret")?;
    assert_eq!(
        branch.fs.read_file(b"out", None),
        Err(os::HostError::Denied)
    );
    assert!(matches!(branch.diff(), Err(os::HostError::Denied)));
    let empty = Os::create_lite(os::Create::default())?;
    assert!(matches!(empty.fork(), Err(os::HostError::Denied)));
    Ok(())
}

#[test]
fn private_scans_obey_scope_and_limits() -> Result<(), os::HostError> {
    use os::files::{Glob, Grep, Match, Permissions, ScanLimits};
    let os = Os::create_lite(os::Create {
        programs: vec![os::fs()],
        files: vec![
            ("/work/src/sub/b.txt".into(), b"aaa".to_vec()),
            ("/work/src/a.txt".into(), "é\naaa".as_bytes().to_vec()),
            ("/work/src/data".into(), vec![0xff, b'a', b'a']),
            ("/work/src2/out.txt".into(), b"aa".to_vec()),
        ],
        ..Default::default()
    })?;
    let view = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work/src".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(
        view.fs.glob("src", "**/?.txt", ScanLimits::default())?,
        Glob {
            paths: vec!["/work/src/a.txt".into(), "/work/src/sub/b.txt".into()],
            truncated: false,
        }
    );
    let first = || Match {
        path: "/work/src/a.txt".into(),
        line: 2,
        start_byte: 3,
        end_byte: 5,
    };
    let limited = view.fs.grep(
        "src",
        "aa",
        ScanLimits {
            max_results: 1,
            ..Default::default()
        },
    )?;
    assert_eq!(limited.matches, [first()]);
    assert!(limited.truncated);
    let second = Match {
        path: "/work/src/sub/b.txt".into(),
        line: 1,
        start_byte: 0,
        end_byte: 2,
    };
    assert_eq!(
        view.fs.grep("src", "aa", ScanLimits::default())?,
        Grep {
            matches: vec![first(), second],
            truncated: false
        }
    );
    assert_eq!(
        view.fs.glob("/work", "*", ScanLimits::default()),
        Err(os::HostError::Denied)
    );
    assert_eq!(
        view.fs.grep("src2", "aa", ScanLimits::default()),
        Err(os::HostError::Denied)
    );
    assert!(matches!(
        view.fs.open(b"src2/out.txt"),
        Err(os::HostError::Denied)
    ));
    Ok(())
}

#[test]
fn private_patch_checks_entire_version_and_grants() -> Result<(), os::HostError> {
    use os::files::{PatchCommit, Permissions};
    let create = || {
        Os::create_lite(os::Create {
            programs: vec![os::fs()],
            files: vec![
                ("/work/a".into(), b"one\nmiddle\nthree\n".to_vec()),
                ("/work/b".into(), b"four\n".to_vec()),
            ],
            ..Default::default()
        })
    };
    let os = create()?;
    let view = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            write: vec!["/work/a".into()],
        }),
        ..Default::default()
    })?;
    let old = view.fs.read_text("a", None)?;
    let v = &old.file.version;
    let patch = concat!(
        "--- a/a\n+++ b/a\n@@ -1,1 +1,1 @@\n-one\n+1\n@@ -3,1 +3,1 @@\n-three\n+3\n",
        "--- a/b\n+++ b/b\n@@ -1,1 +1,1 @@\n-four\n+4\n"
    );
    assert_eq!(
        create()?.fs.apply_patch("/work", v, patch)?,
        PatchCommit::Conflict
    );
    assert_eq!(
        view.fs.apply_patch("/work", v, patch),
        Err(os::HostError::Denied)
    );
    assert_eq!(
        os.fs.apply_patch("/work", v, "bad")?,
        PatchCommit::InvalidPatch
    );
    assert_eq!(
        os.fs
            .apply_patch("/work", v, &patch.replace("four", "five"))?,
        PatchCommit::NoMatch
    );
    assert_eq!(os.fs.read_text("a", None)?, old);
    let commit = os.fs.apply_patch("/work", v, patch)?;
    let current = os.fs.read_text("b", None)?;
    assert_eq!(current.text, "4\n");
    assert_eq!(os.fs.read_file(b"a", None)?, b"1\nmiddle\n3\n");
    assert_eq!(
        commit,
        PatchCommit::Committed {
            paths: vec![b"/work/a".to_vec(), b"/work/b".to_vec()],
            version: current.file.version,
        }
    );
    assert_eq!(os.fs.apply_patch("/work", v, patch)?, PatchCommit::Conflict);
    Ok(())
}

#[test]
fn private_handles_share_cursor_not_names() -> Result<(), os::HostError> {
    use os::files::Permissions;
    let os = Os::create_lite(os::Create {
        files: vec![("/work/dir/a".into(), b"alpha".to_vec())],
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    let view = os.scope(os::Scope {
        cwd: Some("/work/dir".into()),
        permissions: Some(Permissions {
            read: vec!["/work/dir".into()],
            write: vec!["/work/dir".into()],
        }),
        ..Default::default()
    })?;
    let handle = view.fs.open(b"a")?;
    let other = handle.dup()?;
    assert_eq!(handle.read(2, None)?, b"al");
    assert_eq!(other.read(1, Some(0))?, b"a");
    assert_eq!(handle.read(2, Some(u64::MAX))?, b"");
    assert_eq!(
        view.fs.rename(b"a", b"/work/out"),
        Err(os::HostError::Denied)
    );
    assert_eq!(view.fs.rm(b"/work/out"), Err(os::HostError::Denied));
    view.fs.rename(b"a", b"b\xff")?;
    view.fs.append_file(b"b\xff", b"!")?;
    view.fs.rm(b"b\xff")?;
    assert_eq!(
        view.fs.read_file(b"b\xff", None),
        Err(os::HostError::NotFound)
    );
    handle.close()?;
    view.fs.append_file(b"a", b"bravo")?;
    assert_eq!(other.read(u32::MAX, None)?, b"pha!");
    other.close()?;
    let fresh = view.fs.open(b"a")?;
    assert_eq!(fresh.read(5, None)?, b"bravo");
    os.close();
    assert_eq!(fresh.read(1, None), Err(os::HostError::Closed));
    assert_eq!(fresh.close(), Err(os::HostError::Closed));
    Ok(())
}

#[test]
fn private_reads_own_split_ranges_through_eof() -> Result<(), os::HostError> {
    use os::files::Mode;
    // Split one scalar across two 192 KiB slabs. The last read requests more than remains.
    let prefix = "x".repeat((192 << 10) - 2);
    let contents = format!("{prefix}🦀\nlast");
    let os = Os::create_lite(os::Create {
        files: vec![("/work/data".into(), contents.as_bytes().to_vec())],
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    let text = os.fs.read_text("data", Some((1, 1)))?;
    let bytes = os
        .fs
        .read_file(b"data", Some((prefix.len() as u64, u32::MAX)))?;
    os.fs.write_file(b"data", b"short", Mode::Replace)?;
    os.close();
    assert_eq!(bytes, "🦀\nlast".as_bytes());
    assert_eq!(text.text, format!("{prefix}🦀\n"));
    assert_eq!(text.file.end_byte, (192 << 10) + 3);
    Ok(())
}

#[test]
fn private_writers_share_one_version() -> Result<(), os::HostError> {
    use os::files::{Commit, Mode};
    let os = Os::create(os::Create {
        programs: vec![os::fs(), os::javascript([].into())],
        ..Default::default()
    })?;
    os.fs.write_file(b"log", b"start", Mode::Create)?;
    let before = os.fs.read_text("log", None)?;
    let a = os.scope(os::Scope::default())?;
    let b = os.scope(os::Scope::default())?;
    let (one, two) = thread::scope(|s| {
        let first = s.spawn(|| a.fs.edit(&before.file, "start", "left", false));
        let other = b.fs.edit(&before.file, "start", "right", false);
        (first.join(), other)
    });
    let one = one.map_err(|_| os::HostError::Unsupported)??;
    let two = two?;
    let text = match (one, two) {
        (Commit::Committed { .. }, Commit::Conflict) => "left",
        (Commit::Conflict, Commit::Committed { .. }) => "right",
        _ => return Err(os::HostError::Unsupported),
    };
    assert_eq!(os.fs.read_text("log", None)?.text, text);
    Ok(())
}

#[test]
fn reuse_discards_guest_state_and_preserves_order() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let prior = os
        .js
        .spawn("globalThis.x=7; store('n',9); await tools.left(3)")?;
    assert_eq!(prior.state().status, Status::Waiting);
    let mut next = os.js.spawn_reusing(
        SpawnOptions::from("store('n',typeof x+typeof load('n')); text(await tools.right(4))"),
        Some(prior),
    )?;
    let call = Call::Tool {
        id: 1,
        tool: "right".into(),
        omitted: false,
        input: json!(4),
    };
    assert_eq!(next.state().pending, std::slice::from_ref(&call));
    assert_eq!(
        next.state().events,
        [
            Event::Store {
                key: "n".into(),
                value: json!("undefinedundefined")
            },
            Event::Call(call),
        ]
    );
    assert_eq!(
        next.resolve(1, 42)?.events,
        [Event::Output(Output::Text("42".into()))]
    );
    let limited = os.js.spawn_reusing(
        SpawnOptions::from("for (let i=0;i<100;i++) text(i)").slice(1),
        Some(next),
    )?;
    assert_eq!(limited.state().status, Status::Paused);
    Ok(())
}

#[test]
fn drain_single_effects_across_reuse() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut previous = None;
    for label in ["é", "😃"] {
        let tools = serde_json::value::to_raw_value(&json!([label]))?;
        let mut cell = os.js.spawn_reusing(
            SpawnOptions::from(r#"store('k', await tools['a"b']({label: ALL_TOOLS[0]}))"#)
                .all_tools(&tools),
            previous,
        )?;
        let events: Vec<_> = cell.drain_events().collect();
        assert_eq!(
            events,
            [Event::Call(Call::Tool {
                id: 1,
                tool: "a\"b".into(),
                omitted: false,
                input: json!({"label":label})
            })]
        );
        assert_eq!(cell.state().events, []);
        let reply = serde_json::value::to_raw_value(&json!([label, null]))?;
        assert_eq!(cell.settle_json(1, &reply, false)?.status, Status::Done);
        assert_eq!(
            cell.state().events,
            [Event::Store {
                key: "k".into(),
                value: json!([label, null])
            }]
        );
        previous = Some(cell);
    }
    Ok(())
}

#[test]
fn wait_restore_and_reject() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut cell = os.js.spawn(SpawnOptions {
        language: Language::Ts,
        stored: [("n".into(), json!(3))].into(),
        ..SpawnOptions::from(
            r"
            const n: number = load('n'); text(n); store('n', n+1);
            const a = tools.a({n}); yield_control();
            const timer = setTimeout(() => text('bad'), 55); clearTimeout(timer);
            const b = tools.b().catch(e => e.message); text([await a, await b]);
        ",
        )
    })?;
    let a = Call::Tool {
        id: 1,
        tool: "a".into(),
        omitted: false,
        input: json!({"n":3}),
    };
    let b = Call::Tool {
        id: 3,
        tool: "b".into(),
        omitted: true,
        input: json!(null),
    };
    assert_eq!(
        cell.state().events,
        [
            Event::Output(Output::Text("3".into())),
            Event::Store {
                key: "n".into(),
                value: json!(4)
            },
            Event::Call(a.clone()),
            Event::Yield,
            Event::Call(Call::Timer {
                id: 2,
                delay_ms: 55
            }),
            Event::Cleared(2),
            Event::Call(b.clone()),
        ]
    );
    assert_eq!(cell.proceed(), Err(Error::NotPaused));
    assert_eq!(cell.resolve(2, json!(null)), Err(Error::UnknownCall));
    let mut snapshot = cell.snapshot()?;
    drop(cell);
    let mut cell = os.js.restore(&snapshot)?;
    snapshot.pop();
    assert!(matches!(os.js.restore(&snapshot), Err(Error::Restore)));
    assert_eq!(cell.state().pending, [a.clone(), b]);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    assert_eq!(cell.reject(3, "denied")?.pending, [a]);
    assert_eq!(
        cell.resolve(1, json!(4))?.events,
        [Event::Output(Output::Text(r#"[4,"denied"]"#.into()))]
    );
    assert_eq!(cell.state().status, Status::Done);
    assert_eq!(cell.snapshot(), Err(Error::Snapshot));
    Ok(())
}

#[test]
fn paused_restore_recovers_outstanding_sibling() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut cell = os.js.spawn(
        SpawnOptions::from(
            "text('once'); const b=tools.b(); await tools.a();
             for(let i=0;i<5000;i++){} text(await b)",
        )
        .slice(1000),
    )?;
    assert_eq!(cell.state().status, Status::Waiting);
    assert_eq!(cell.resolve(2, json!(null))?.status, Status::Paused);
    assert_eq!(cell.state().events, Vec::<Event>::new());
    let mut restored = os.js.restore(&cell.snapshot()?)?;
    assert_eq!(restored.state().status, Status::Paused);
    for _ in 0..256 {
        if restored.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(restored.state().status, Status::Waiting);
    assert_eq!(restored.state().pending.first().map(Call::id), Some(1));
    assert_eq!(
        restored.resolve(1, json!(7))?.events,
        [Event::Output(Output::Text("7".into()))]
    );
    Ok(())
}

// Require a wake for progress, including the timer path, without an executor dependency.
struct Parker(thread::Thread);
impl Wake for Parker {
    fn wake(self: Arc<Self>) {
        self.0.unpark();
    }
}

fn wait<F: Future + Send>(future: F) -> F::Output {
    let mut future = pin!(future);
    let waker = Waker::from(Arc::new(Parker(thread::current())));
    let until = Instant::now() + Duration::from_secs(10);
    loop {
        if let Poll::Ready(output) = future.as_mut().poll(&mut Context::from_waker(&waker)) {
            return output;
        }
        assert!(Instant::now() < until);
        thread::park_timeout(until.saturating_duration_since(Instant::now()));
    }
}

#[test]
fn machine_scopes_and_stops() -> Result<(), os::HostError> {
    let os = Os::with_tool("price", |id, input| async move {
        if input == "missing" {
            return Err(format!("Unknown item in call {id}").into());
        }
        Ok(json!(21))
    })?;
    let view = os.scope(os::Scope {
        programs: Some(vec!["js".into()]),
        ..Default::default()
    })?;
    let bare = view.scope(os::Scope::default().tools(vec![]))?;
    assert_eq!(
        bare.capabilities(),
        &os::Capabilities {
            commands: vec![],
            languages: vec!["js".into()],
            host_tools: vec![],
        }
    );
    assert!(matches!(
        bare.scope(os::Scope::default().tools(vec!["price".into()])),
        Err(os::HostError::Denied)
    ));
    assert_eq!(
        wait(view.js.exec(os::Exec {
            programs: Some(vec![]),
            source: "text(42)",
            ..Default::default()
        })),
        Err(os::HostError::Denied)
    );
    assert_eq!(
        wait(
            view.js
                .exec(os::Exec::from("await tools.price()").tools(vec![]))
        )?,
        os::Receipt {
            status: os::Outcome::Failed(os::Reason::PermissionDenied),
            output: vec![],
        }
    );
    for (source, text) in [
        ("globalThis.x=1;text(2 * await tools.price())", "42"),
        (
            "text(await tools.price('missing').catch(e => e.message))",
            "Unknown item in call 1",
        ),
        (
            "text([typeof x,Date.now(),performance.now()])",
            "[\"undefined\",0,0]",
        ),
    ] {
        assert_eq!(
            wait(view.js.exec(source))?,
            os::Receipt {
                status: os::Outcome::Exited(0),
                output: vec![Output::Text(text.into())],
            }
        );
    }
    assert_eq!(
        wait(bare.js.exec("await tools.price()"))?,
        os::Receipt {
            status: os::Outcome::Failed(os::Reason::PermissionDenied),
            output: vec![],
        }
    );
    Ok(())
}

#[test]
fn machine_limits_differ_from_guest_errors() -> Result<(), os::HostError> {
    let os = Os::new()?;
    let bare = os.scope(os::Scope {
        limits: os::Limits {
            fuel: Some(100_000),
            memory_bytes: Some(2 << 20),
            ..Default::default()
        },
        ..Default::default()
    })?;
    for memory in [(2 << 20) - 1, (2 << 20) + 1] {
        assert_eq!(
            wait(bare.js.exec(os::Exec {
                limits: os::Limits {
                    memory_bytes: Some(memory),
                    ..Default::default()
                },
                ..Default::default()
            })),
            Err(os::HostError::Limit)
        );
    }
    for (source, status) in [
        (
            "throw 'the cell ran past its step budget'",
            os::Outcome::Failed(os::Reason::Guest),
        ),
        ("for(;;){}", os::Outcome::Limited(os::Limit::Fuel)),
        (
            "let a=[];for(;;)a.push(new Array(1000).fill(100))",
            os::Outcome::Limited(os::Limit::MemoryBytes),
        ),
    ] {
        assert_eq!(
            wait(bare.js.exec(source))?,
            os::Receipt {
                status,
                output: vec![]
            }
        );
    }
    Ok(())
}

#[test]
fn machine_close_interrupts_a_wait() -> Result<(), os::HostError> {
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    let owner = Os::with_tool("hold", move |_, _| {
        assert!(tx.try_send(()).is_ok());
        pending()
    })?;
    let view = owner.scope(os::Scope::default())?;
    thread::scope(|scope| {
        scope.spawn(|| {
            assert_eq!(
                wait(view.js.exec("await tools.hold()")),
                Ok(os::Receipt {
                    status: os::Outcome::Cancelled,
                    output: vec![]
                })
            );
        });
        assert_eq!(rx.recv_timeout(Duration::from_secs(5)), Ok(()));
        owner.close();
        owner.close();
    });
    assert_eq!(
        wait(view.js.exec(os::Exec::default())),
        Err(os::HostError::Closed)
    );
    Ok(())
}

#[test]
fn session_listeners_detach_and_release_captures() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut session = os.js.new_session()?;
    let (send, recv) = std::sync::mpsc::sync_channel(6);
    let observe = |tag| {
        let send = send.clone();
        move |event: &Event| {
            assert!(
                send.try_send((tag, matches!(event, Event::Output(_))))
                    .is_ok()
            );
        }
    };
    let first = session.on(zembed::EventKind::Text, observe('a'));
    let second = session.on(zembed::EventKind::All, observe('b'));
    wait(session.exec(ExecOptions::from("store('x', 1); text(2)").on_event(observe('c'))))?;
    drop(first);
    wait(session.exec("text(3)"))?;
    drop(send);
    drop(session);
    assert_eq!(
        recv.try_iter().collect::<Vec<_>>(),
        [
            ('b', false),
            ('c', false),
            ('a', true),
            ('b', true),
            ('c', true),
            ('b', true),
        ]
    );
    assert_eq!(
        recv.try_recv(),
        Err(std::sync::mpsc::TryRecvError::Disconnected)
    );
    drop(second);
    Ok(())
}

#[test]
fn session_exec_preserves_bindings_and_reports_only_turn_writes()
-> Result<(), Box<dyn std::error::Error>> {
    let os = Os::with_tool("echo", |_, input| async move { Ok(input) })?;
    let mut session = os
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(3))].into()))?;
    let mut stores = Vec::new();
    let first = wait(
        session.exec(
            ExecOptions::from(
                "let n: number = await tools.echo(load('seed'));
                 const bump = () => ++n; store('a', bump())",
            )
            .language(Language::Ts)
            .on_event(|event| {
                if let Event::Store { key, value } = event {
                    stores.push((key.clone(), value.clone()));
                }
            }),
        ),
    )?;
    assert_eq!(stores, [("a".into(), json!(4))]);
    assert_eq!(
        first,
        ExecResult {
            status: Status::Done,
            output: vec![],
            stored: [("a".into(), json!(4))].into(),
            error: None,
        }
    );
    let failed = session.spawn("bump(); throw new Error('oops')")?;
    assert_eq!(failed.state().status, Status::Failed);
    assert!(
        failed
            .state()
            .error
            .as_ref()
            .is_some_and(|e| e.message.contains("oops"))
    );
    drop(failed);
    let mut restored = os.js.session().restore(&session.snapshot()?)?;
    assert!(restored.current().is_none());
    let next = wait(restored.exec("text(load('a')); store('b', bump())"))?;
    assert_eq!(
        next,
        ExecResult {
            status: Status::Done,
            output: vec![Output::Text("4".into())],
            stored: [("b".into(), json!(6))].into(),
            error: None,
        }
    );
    Ok(())
}

#[test]
fn session_restores_active_turn_without_replay() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut session = os.js.new_session()?;
    let mut active = session.spawn(TurnOptions {
        limits: TurnLimits {
            slice: 500,
            ..Default::default()
        },
        ..TurnOptions::from("let n=0; for(let i=1;i<=5000;i++) n+=i; n+=await tools.offset(1)")
    })?;
    assert_eq!(active.state().status, Status::Paused);
    let paused = active.snapshot()?;
    drop(active);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    assert!(matches!(os.js.restore(&paused), Err(Error::Restore)));
    let mut restored = os.js.session().restore(&paused)?;
    let mut active = restored.current().ok_or(Error::SessionUnavailable)?;
    for _ in 0..256 {
        if active.proceed()?.status != Status::Paused {
            break;
        }
    }
    assert_eq!(active.state().status, Status::Waiting);
    let mut waiting = os.js.session().restore(&active.snapshot()?)?;
    assert!(matches!(waiting.spawn(""), Err(Error::SessionUnavailable)));
    let mut current = waiting.current().ok_or(Error::SessionUnavailable)?;
    assert_eq!(
        current.state(),
        &State {
            status: Status::Waiting,
            events: vec![],
            error: None,
            pending: vec![Call::Tool {
                id: 1,
                tool: "offset".into(),
                input: json!(1),
                omitted: false
            }],
        }
    );
    assert_eq!(current.resolve(2, 42), Err(Error::UnknownCall));
    assert_eq!(current.resolve(1, 42)?.status, Status::Done);
    drop(current);
    // The inclusive sum is 5000 * 5001 / 2, plus the tool reply.
    assert_eq!(
        waiting.spawn("text(n)")?.state().events,
        [Event::Output(Output::Text("12502542".into()))]
    );
    Ok(())
}

#[test]
fn session_exhaustion_requires_restore() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut session = os.js.session().create(SessionOptions {
        limits: Limits {
            max_checks: 1,
            ..Default::default()
        },
        ..Default::default()
    })?;
    let before = session.snapshot()?;
    let result = wait(session.exec(ExecOptions {
        spawn: TurnOptions {
            limits: TurnLimits {
                max_checks: 100,
                slice: 0,
            },
            ..TurnOptions::from("for(let i=0;i<50000;i++) {}")
        },
        ..Default::default()
    }))?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(session.snapshot(), Err(Error::SessionUnavailable));
    assert!(matches!(session.spawn(""), Err(Error::SessionUnavailable)));
    let mut restored = os.js.session().restore(&before)?;
    assert_eq!(
        restored.spawn("text(42)")?.state().events,
        [Event::Output(Output::Text("42".into()))]
    );
    Ok(())
}

#[test]
fn session_tools_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::with_tool("echo", |_, input| async move { Ok(input) })?;
    let script = "text(await tools.echo(7).catch(e=>e.message));
                  text(await tools.other().catch(e=>e.message))";
    let mut session = os.js.new_session()?;
    for (allow, first) in [
        (None, "7"),
        (Some(vec![]), "Unknown tool: echo"),
        (Some(vec!["echo".into(), "other".into()]), "7"),
    ] {
        let result = wait(session.exec(ExecOptions {
            allowed_tools: allow,
            ..ExecOptions::from(script)
        }))?;
        assert_eq!(result.status, Status::Done);
        assert_eq!(result.error, None);
        assert_eq!(result.stored, zembed::Stored::new());
        assert_eq!(
            result.output,
            [
                Output::Text(first.into()),
                Output::Text("Unknown tool: other".into())
            ]
        );
    }
    Ok(())
}

#[test]
fn machine_budgets_survive_zero_and_restore() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
                limits: Limits {
                    max_checks: 1,
                    ..Default::default()
                },
                storage_bytes: Some(1),
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let script = "for(let i=0;i<100000;i++){} text(1)";
    for max_checks in [0, 10, Limits::default().max_checks] {
        let mut session = os.js.new_session()?;
        let result = wait(session.exec(ExecOptions {
            spawn: TurnOptions {
                limits: TurnLimits {
                    max_checks,
                    ..Default::default()
                },
                ..TurnOptions::from(script)
            },
            ..Default::default()
        }))?;
        assert_eq!(result.status, Status::Failed);
        assert_eq!(
            result.error.map(|e| e.message).as_deref(),
            Some("the cell ran past its step budget")
        );
        assert_eq!(result.output, []);
    }
    let other = Os::new()?;
    let mut prior = other
        .js
        .spawn(format!("await tools.a(); {script}").as_str())?;
    let mut restored = os.js.restore(&prior.snapshot()?)?;
    assert_eq!(restored.state().events, []);
    assert_eq!(restored.resolve(1, json!(null))?.status, Status::Failed);
    let full = os.js.spawn(SpawnOptions {
        storage_bytes: 200,
        ..SpawnOptions::from("store('x', 1)")
    })?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(matches!(
        os.js.spawn(SpawnOptions {
            limits: Limits {
                memory_bytes: (1 << 20) - 1,
                ..Default::default()
            },
            ..Default::default()
        }),
        Err(Error::Open)
    ));
    Ok(())
}

#[cfg(feature = "web")]
#[test]
fn synchronous_sources_follow_the_cell() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Clock, Grants, Sandbox};
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
                sandbox: Sandbox {
                    clock: Some(Clock {
                        wall: Arc::new(|| 1234.0),
                        monotonic: Arc::new(|| 17.0),
                    }),
                    random: Some(Arc::new(|| 0.25)),
                    bytes: Some(Arc::new(|bytes| {
                        bytes.fill(9);
                        true
                    })),
                    ..Default::default()
                },
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let mut cell = os.js.spawn(SpawnOptions::from(
        "await tools.resume(); text([Date.now(), performance.now(),
        Math.random(), crypto.getRandomValues(new Uint8Array(1))[0]])",
    ))?;
    let mut restored =
        os.js
            .restore_scoped(&cell.snapshot()?, Limits::default(), Grants::default())?;
    assert_eq!(restored.state().events, []);
    let state = restored.resolve(1, json!(null))?;
    assert_eq!(state.status, Status::Done, "{state:?}");
    assert_eq!(
        state.events,
        [Event::Output(Output::Text("[1234,17,0.25,9]".into()))]
    );
    let restricted = os.js.spawn_reusing(
        SpawnOptions {
            sandbox: Grants {
                bytes: Some(false),
                ..Default::default()
            },
            ..SpawnOptions::from(
                "try { crypto.getRandomValues(new Uint8Array(1)) } catch { text(Date.now()) }",
            )
        },
        Some(cell),
    )?;
    assert_eq!(
        restricted.state().events,
        [Event::Output(Output::Text("1234".into()))]
    );
    Ok(())
}

#[cfg(feature = "node")]
#[test]
fn workspace_roots_and_environment_only_narrow() -> Result<(), Box<dyn std::error::Error>> {
    use zembed::{Grants, Sandbox};
    let os = Os::create(os::Create {
        programs: vec![
            os::JavaScriptOptions {
                sandbox: Sandbox {
                    env: [("KEEP".into(), "yes".into()), ("DROP".into(), "no".into())].into(),
                    read: vec!["/work".into()],
                    write: vec!["/work".into()],
                    fs: Some(Arc::new(|request| match request.get("path")?.as_str()? {
                        "/work" => Some(json!({"kind":"dir"})),
                        _ => Some(json!({"kind":"file", "data":"b2s="})),
                    })),
                    ..Default::default()
                },
                ..Default::default()
            }
            .into(),
        ],
        ..Default::default()
    })?;
    let cell = os.js.spawn(SpawnOptions {
        sandbox: Grants {
            env: Some(vec!["KEEP".into(), "MISSING".into()]),
            read: Some(vec!["/".into()]),
            write: Some(vec![]),
            ..Default::default()
        },
        ..SpawnOptions::from(
            "const fs=require('node:fs');
            text([process.env.KEEP, process.env.DROP, process.env.MISSING,
                  fs.readFileSync('/work/item','utf8'), fs.existsSync('/worker')]);
            try { fs.writeFileSync('/work/item','bad') } catch { text('denied') }",
        )
    })?;
    assert_eq!(cell.state().status, Status::Done, "{:?}", cell.state());
    assert_eq!(
        cell.state().events,
        [
            Event::Output(Output::Text(r#"["yes",null,null,"ok",false]"#.into())),
            Event::Output(Output::Text("denied".into()))
        ]
    );
    Ok(())
}

#[test]
fn concurrent_tools_and_timers() -> Result<(), Box<dyn std::error::Error>> {
    // A session drains the loser of Promise.race before the next turn can start.
    let slow = |_, _| {
        let mut first = true;
        poll_fn(move |cx| {
            if std::mem::take(&mut first) {
                cx.waker().wake_by_ref();
                Poll::Pending
            } else {
                Poll::Ready(Ok(json!(0)))
            }
        })
    };
    let os = Os::with_program(
        os::JavaScriptOptions::default()
            .tool("slow", slow)
            .tool("echo", |_, input| async move { Ok(input) }),
    )?;
    let mut session = os
        .js
        .session()
        .create(SessionOptions::default().stored([("seed".into(), json!(9))].into()))?;
    let result = wait(session.exec(
        r"
            const timer = setTimeout(() => text('bad'), 1000);
            const winner = await Promise.race([tools.slow(), tools.echo(load('seed'))]);
            clearTimeout(timer); store('answer', winner);
            await new Promise(resolve => setTimeout(resolve, 2));
            text(load('answer')); image('data:image/png;base64,AA==');
            try { await tools.missing() } catch (e) { text(e.message) }
        ",
    ))?;
    assert_eq!(result.status, Status::Done);
    assert_eq!(result.stored, [("answer".to_owned(), json!(9))].into());
    assert_eq!(result.error, None);
    assert_eq!(
        result.output,
        [
            Output::Text("9".into()),
            Output::Image {
                data_url: "data:image/png;base64,AA==".into(),
                detail: "high".into()
            },
            Output::Text("Unknown tool: missing".into()),
        ]
    );
    Ok(())
}

#[test]
fn output_budget_spans_reports() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::with_tool("next", |_, _| async { Ok(json!(null)) })?;
    let mut session = os.js.new_session()?;
    let result = wait(session.exec(
        "const s='x'.repeat(1048576);
         for(let i=0;i<16;i++){text(s); await tools.next()} text('!')",
    ))?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(result.output.len(), 16);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("Output exceeds 16 MiB.".into())
    );
    Ok(())
}

#[test]
fn cancellation_and_limits() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::new()?;
    let mut first = true;
    let mut session = os.js.new_session()?;
    let result = wait(session.exec(ExecOptions {
        cancel: Some(Box::pin(poll_fn(move |_| {
            if std::mem::take(&mut first) {
                Poll::Pending
            } else {
                Poll::Ready(())
            }
        }))),
        ..ExecOptions::from("for (;;) {}")
    }));
    assert_eq!(result, Err(Error::Canceled));
    let mut session = os.js.new_session()?;
    let result =
        wait(session.exec("for(let i=0;i<257;i++) tools.f(i); await new Promise(()=>{});"));
    let result = result?;
    assert_eq!(result.status, Status::Failed);
    assert_eq!(
        result.error.map(|e| e.message),
        Some("More than 256 pending calls.".into())
    );
    let stalled = os.js.spawn("await new Promise(()=>{})")?;
    assert_eq!(stalled.state().status, Status::Failed);
    assert!(stalled.state().error.is_some());
    assert!(matches!(
        os.js.spawn("setTimeout(() => {}, 4294967296)"),
        Err(Error::TimerLimit)
    ));
    let full = os.js.spawn(SpawnOptions {
        storage_bytes: 1,
        ..SpawnOptions::from("store('x', 1)")
    })?;
    assert_eq!(full.state().status, Status::Failed);
    assert!(
        full.state()
            .error
            .as_ref()
            .is_some_and(|e| e.message.contains("Unable to store"))
    );
    Ok(())
}
