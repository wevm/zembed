//! Drive direct commands and pipelines through the public machine and native scheduler.
use zembed::{
    Os,
    os::{
        self, HostError,
        files::Permissions,
        jobs::{Action, Context, FileKind, Invocation, Options, Receipt, Reply, Status},
    },
};

fn receipt(status: Status, stdout: &[u8], fuel: u64) -> Receipt {
    Receipt {
        status,
        stdout: stdout.to_vec(),
        stderr: vec![],
        truncated: false,
        fuel,
    }
}

#[test]
fn process_utilities_inherit_only_registered_children() -> Result<(), HostError> {
    let os = Os::create_lite(os::Create::default().programs(vec![os::sh()]))?;
    let batch = Options {
        name: "xargs",
        args: &["-0"],
        stdin: b"a\0b\0",
        ..Options::default()
    };
    // Two reads, spawn and exit, plus two polls and two argument bytes for echo.
    assert_eq!(
        os.command.exec(batch)?,
        receipt(Status::Exited(0), b"a b\n", 8)
    );
    let view = os.scope(os::Scope {
        programs: Some(vec!["yes".into(), "xargs".into()]),
        limits: os::Limits {
            fuel: Some(1),
            output_bytes: Some(4),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(view.command.exec(batch), Err(HostError::Denied));
    assert_eq!(
        view.command.exec(Options {
            name: "yes",
            ..Default::default()
        })?,
        Receipt {
            truncated: true,
            ..receipt(Status::Limited, b"y\ny\n", 1)
        }
    );
    Ok(())
}

#[test]
fn timers_require_clock_and_inherit_the_lower_ceiling() -> Result<(), HostError> {
    let sleep = Options {
        name: "sleep",
        args: &["0.002"],
        ..Default::default()
    };
    let clock = || {
        Some(Permissions {
            clock: true,
            ..Default::default()
        })
    };
    let limit = |ms| os::Limits {
        timer_ms: Some(ms),
        ..Default::default()
    };
    let bare = Os::create_lite(os::Create::default().programs(vec![os::sh()]))?;
    assert_eq!(bare.command.exec(sleep), Err(HostError::Denied));
    assert!(matches!(
        Os::create_lite(os::Create {
            limits: limit(86_400_001),
            ..Default::default()
        }),
        Err(HostError::Limit)
    ));

    let os = Os::create_lite(os::Create {
        programs: vec![os::sh()],
        permissions: clock(),
        ..Default::default()
    })?;
    let mut day = os.command.spawn(Options {
        args: &["1d"],
        ..sleep
    })?;
    assert_eq!(day.cancel()?, &receipt(Status::Cancelled, b"", 0));
    let scoped = os.scope(os::Scope {
        limits: limit(2),
        ..Default::default()
    })?;
    let zero = scoped.scope(os::Scope {
        limits: limit(0),
        ..Default::default()
    })?;
    assert_eq!(zero.command.exec(sleep), Err(HostError::Limit));
    assert_eq!(
        zero.command.exec(Options {
            args: &["0"],
            ..sleep
        })?,
        receipt(Status::Exited(0), b"", 1)
    );
    assert!(matches!(
        zero.scope(os::Scope {
            limits: limit(1),
            ..Default::default()
        }),
        Err(HostError::Limit)
    ));
    let denied = scoped.scope(os::Scope {
        permissions: Some(Permissions::default()),
        ..Default::default()
    })?;
    assert_eq!(denied.command.exec(sleep), Err(HostError::Denied));
    assert!(matches!(
        denied.scope(os::Scope {
            permissions: clock(),
            ..Default::default()
        }),
        Err(HostError::Denied)
    ));
    Ok(())
}

#[test]
fn timeout_bounds_a_granted_child_sleep() -> Result<(), HostError> {
    let os = Os::create_lite(os::Create {
        programs: vec![os::sh()],
        permissions: Some(Permissions {
            clock: true,
            ..Default::default()
        }),
        limits: os::Limits {
            timer_ms: Some(2),
            ..Default::default()
        },
        ..Default::default()
    })?;
    let start = std::time::Instant::now();
    assert_eq!(
        os.command.exec(Options {
            name: "sleep",
            args: &["0.002"],
            ..Default::default()
        })?,
        receipt(Status::Exited(0), b"", 2)
    );
    assert!(start.elapsed() >= std::time::Duration::from_millis(2));
    for name in ["timeout", "gtimeout"] {
        let timed = Options {
            name,
            args: &["0.002", "sleep", "1"],
            ..Default::default()
        };
        assert_eq!(
            os.command.exec(timed)?,
            receipt(Status::Exited(124), b"", 4)
        );
        let wrapper = os.scope(os::Scope {
            programs: Some(vec![name.into()]),
            ..Default::default()
        })?;
        assert_eq!(wrapper.command.exec(timed), Err(HostError::Denied));
    }
    Ok(())
}

#[test]
fn utility_registration_and_admission() -> Result<(), HostError> {
    let callback = || os::command("cat", |_| Action::Exit(9));
    let host = Os::create_lite(os::Create::default().programs(vec![callback()]))?;
    let unsupported = Options {
        name: "cat",
        args: &["-n"],
        ..Options::default()
    };
    assert_eq!(
        host.command.exec(unsupported)?,
        receipt(Status::Exited(9), b"", 1)
    );
    for programs in [vec![callback(), os::sh()], vec![os::sh(), callback()]] {
        assert!(matches!(
            Os::create_lite(os::Create::default().programs(programs)),
            Err(HostError::Unsupported)
        ));
    }
    let os = Os::create_lite(os::Create::default().programs(vec![os::sh()]))?;
    for options in [
        unsupported,
        Options {
            name: "tee",
            args: &["a", "b"],
            ..unsupported
        },
    ] {
        assert!(matches!(
            os.command.spawn(options),
            Err(HostError::Unsupported)
        ));
    }
    let sort = Options {
        name: "sort",
        stdin: b"b\na\n",
        ..Options::default()
    };
    let view = os.scope(os::Scope {
        programs: Some(vec!["sort".into()]),
        ..Default::default()
    })?;
    assert_eq!(view.capabilities().commands, ["sort"]);
    assert_eq!(view.capabilities().languages, Vec::<String>::new());
    assert_eq!(view.command.exec(unsupported), Err(HostError::Denied));
    assert_eq!(
        view.command.exec(sort)?,
        receipt(Status::Exited(0), b"a\nb\n", 8)
    );
    assert!(matches!(
        view.scope(os::Scope {
            programs: Some(vec!["cat".into()]),
            ..Default::default()
        }),
        Err(HostError::Denied)
    ));
    Ok(())
}

#[test]
fn binary_jobs_obey_the_named_grant_and_fuel_ceiling() -> Result<(), HostError> {
    let os = Os::create_lite(os::Create::default().programs(vec![os::sh()]))?;
    let bounded = os.scope(os::Scope::default().fuel(7))?;
    let digest = b"c933d2fe5a3675b959c287c271739ac2db888cc8c0d68c1c5b58ac5b80f5d735  -\n";
    for (name, other, output) in [
        ("base64", "sha256sum", b"/wAK\n".as_slice()),
        ("sha256sum", "base64", digest.as_slice()),
    ] {
        let view = bounded.scope(os::Scope {
            programs: Some(vec![name.into()]),
            ..Default::default()
        })?;
        let input = Options {
            name,
            stdin: &[255, 0, 10],
            ..Default::default()
        };
        assert_eq!(
            view.command.exec(input)?,
            receipt(Status::Exited(0), output, 7)
        );
        assert_eq!(
            view.command.exec(Options {
                name: other,
                ..input
            }),
            Err(HostError::Denied)
        );
        let low = view.scope(os::Scope::default().fuel(1))?;
        assert_eq!(low.command.exec(input)?, receipt(Status::Limited, b"", 1));
    }
    Ok(())
}

#[test]
fn utilities_share_only_scoped_files_at_use() -> Result<(), HostError> {
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::sh()])
            .files(vec![("/work/src/log".into(), b"B".to_vec())]),
    )?;
    assert_eq!(os.fs.read_file(b"src/log", None), Err(HostError::Denied));
    let reader = os.scope(os::Scope {
        programs: Some(vec!["cat".into()]),
        permissions: Some(Permissions {
            read: vec!["/work/src/log".into()],
            write: vec![],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let cat = Options {
        name: "cat",
        args: &["/work/src/log"],
        ..Options::default()
    };
    let mut job = reader.command.spawn(cat)?;
    let writer = os.scope(os::Scope {
        cwd: Some("/work/src".into()),
        permissions: Some(Permissions {
            read: vec![],
            write: vec!["/work/src/log".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let tee = Options {
        name: "tee",
        args: &["-a", "log"],
        stdin: b"A",
        network_id: None,
    };
    assert_eq!(
        writer.command.exec(tee)?,
        receipt(Status::Exited(0), b"A", 5)
    );
    // Cat spends three polls plus the argument and input byte counts.
    assert_eq!(job.wait()?, &receipt(Status::Exited(0), b"BA", 18));
    assert_eq!(writer.command.exec(cat)?, receipt(Status::Failed, b"", 2));
    for path in [
        "/work/src/other",
        "/tmp/log",
        "/etc/hosts",
        "/w",
        "/w/src/log",
        "../log",
    ] {
        assert_eq!(
            reader.command.exec(Options {
                args: &[path],
                ..cat
            })?,
            receipt(Status::Failed, b"", 2)
        );
    }
    assert_eq!(
        os.command.exec(Options {
            args: &["missing"],
            ..cat
        })?,
        receipt(Status::Exited(1), b"", 2)
    );
    let bare = reader.scope(os::Scope {
        permissions: Some(Permissions::default()),
        ..Default::default()
    })?;
    assert_eq!(bare.command.exec(cat)?, receipt(Status::Failed, b"", 2));
    Ok(())
}

#[test]
fn direct_file_jobs_obey_scoped_paths() -> Result<(), HostError> {
    let os = Os::create_lite(os::Create::default().programs(vec![os::sh()]).files(vec![
        ("/work/src/z".into(), b"keep".to_vec()),
        ("/work/src/a".into(), b"move".to_vec()),
        ("/work/src/.hidden".into(), vec![]),
        ("/work/src/sub/file".into(), vec![]),
        ("/work/other".into(), vec![]),
    ]))?;
    let view = os.scope(os::Scope {
        cwd: Some("/work/src".into()),
        programs: Some(vec!["ls".into(), "mv".into(), "rm".into()]),
        permissions: Some(Permissions {
            read: vec!["/work/src".into()],
            write: vec!["/work/src/a".into(), "/work/src/b".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(view.capabilities().commands, ["ls", "mv", "rm"]);
    let run = |name, args| {
        view.command.exec(Options {
            name,
            args,
            ..Default::default()
        })
    };
    let denied = receipt(Status::Failed, b"", 2);
    // Listing charges for argument and reply bytes in addition to each poll.
    assert_eq!(
        run("ls", &["/work/other"])?,
        receipt(Status::Failed, b"", 13)
    );
    assert_eq!(run("mv", &["a", "z"])?, denied);
    assert_eq!(run("mv", &["z", "b"])?, denied);
    assert_eq!(run("rm", &["-f", "z"])?, denied);
    assert_eq!(
        run("ls", &[])?,
        receipt(Status::Exited(0), b"a\nsub\nz\n", 11)
    );
    let ok = receipt(Status::Exited(0), b"", 2);
    assert_eq!(run("mv", &["a", "b"])?, ok);
    assert_eq!(run("ls", &["b"])?, receipt(Status::Exited(0), b"b\n", 6));
    assert_eq!(
        os.command.exec(Options {
            name: "cat",
            args: &["src/b"],
            ..Default::default()
        })?,
        receipt(Status::Exited(0), b"move", 12)
    );
    assert_eq!(run("rm", &["-f", "b"])?, ok);
    assert_eq!(run("rm", &["-f", "b"])?, ok);
    assert_eq!(run("ls", &[])?, receipt(Status::Exited(0), b"sub\nz\n", 9));
    Ok(())
}

#[test]
fn cancelled_and_limited_utilities_do_not_write() -> Result<(), HostError> {
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::fs(), os::sh(), os::command("scratch", scratch)])
            .files(vec![
                ("/work/log".into(), b"old".to_vec()),
                ("/work/large".into(), vec![0; 65537]),
            ]),
    )?;
    // Host callbacks have no volume binding, even beside a utility with read access.
    assert_eq!(
        os.command.exec(Options {
            name: "scratch",
            args: &["/work/log"],
            ..Options::default()
        })?,
        receipt(Status::Exited(2), b"", 2)
    );
    let tee = Options {
        name: "tee",
        args: &["log"],
        stdin: b"X",
        network_id: None,
    };
    let reader = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            write: vec![],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(reader.command.exec(tee)?, receipt(Status::Failed, b"", 4));
    assert_eq!(
        reader.command.exec(Options {
            name: "cat",
            args: &["large"],
            ..Options::default()
        })?,
        receipt(Status::Limited, b"", 1)
    );
    let mut pending = os.command.spawn(tee)?;
    assert_eq!(pending.cancel()?, &receipt(Status::Cancelled, b"", 0));
    assert_eq!(pending.wait()?, &receipt(Status::Cancelled, b"", 0));
    let view = os.scope(os::Scope {
        limits: os::Limits {
            io_bytes: Some(1),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(view.command.exec(tee)?, receipt(Status::Limited, b"", 3));
    let cat = Options {
        name: "cat",
        args: &["log"],
        ..Options::default()
    };
    assert_eq!(view.command.exec(cat)?, receipt(Status::Limited, b"", 1));
    assert_eq!(os.fs.read_file(b"log", None)?, b"old");
    assert_eq!(os.command.exec(tee)?, receipt(Status::Exited(0), b"X", 5));
    assert_eq!(os.fs.read_file(b"log", None)?, b"X");
    Ok(())
}

#[test]
fn bytes_and_continuation() -> Result<(), HostError> {
    let os = Os::with_program(os::command("copy", |ctx| {
        assert_eq!(ctx.name, "copy");
        assert_eq!(ctx.args, ["$HOME", "a b", "λ"]);
        assert_eq!(ctx.state.len(), 65536);
        assert!(!ctx.broken);
        let Some(step) = ctx.state.last_mut() else {
            return Action::Fail;
        };
        *step += 1;
        match *step {
            1 if ctx.initial => Action::Read(3),
            2 if ctx.count == 3 => Action::Stdout(ctx.input.to_vec()),
            3 if ctx.count == 3 => Action::Read(1),
            4 if ctx.eof => Action::Stderr(vec![254]),
            5 if ctx.count == 1 => Action::Exit(127),
            _ => Action::Fail,
        }
    }))?;
    let mut job = os.command.spawn(Options {
        name: "copy",
        args: &["$HOME", "a b", "λ"],
        stdin: &[255, 0, 10],
        network_id: None,
    })?;
    let expected = Receipt {
        status: Status::Exited(127),
        stdout: vec![255, 0, 10],
        stderr: vec![254],
        truncated: false,
        fuel: 5,
    };
    assert_eq!(job.wait()?, &expected);
    assert_eq!(job.cancel()?, &expected);
    Ok(())
}

fn pipeline() -> Result<Os, HostError> {
    Os::create_lite(os::Create::default().programs(vec![
        os::command("pipe", |ctx| {
            if !ctx.initial {
                return Action::Exit(ctx.code);
            }
            Action::Pipeline(vec![
                Invocation {
                    name: "send".into(),
                    args: vec!["abc".into()],
                },
                Invocation {
                    name: "take".into(),
                    ..Invocation::default()
                },
            ])
        }),
        os::command("send", |ctx| {
            if ctx.initial {
                Action::Stdout(ctx.args.concat().into_bytes())
            } else {
                Action::Exit(0)
            }
        }),
        os::command("take", |ctx| {
            if ctx.initial {
                Action::Read(8)
            } else if ctx.input == b"abc" {
                Action::Exit(7)
            } else {
                Action::Fail
            }
        }),
    ]))
}

#[test]
fn descendants_use_the_same_registry() -> Result<(), HostError> {
    let os = pipeline()?;
    let input = Options {
        name: "pipe",
        ..Options::default()
    };
    assert_eq!(
        os.command.exec(input)?,
        Receipt {
            status: Status::Exited(7),
            stdout: vec![],
            stderr: vec![],
            truncated: false,
            fuel: 6,
        }
    );
    let view = os.scope(os::Scope {
        programs: Some(vec!["pipe".into(), "send".into()]),
        ..os::Scope::default()
    })?;
    assert_eq!(view.capabilities().commands, ["pipe", "send"]);
    assert_eq!(view.capabilities().languages, Vec::<String>::new());
    assert_eq!(
        view.command.exec(input)?,
        Receipt {
            status: Status::Failed,
            stdout: vec![],
            stderr: vec![],
            truncated: false,
            fuel: 1,
        }
    );
    assert_eq!(
        view.command.exec(Options {
            name: "take",
            ..input
        }),
        Err(HostError::Denied)
    );
    assert!(matches!(
        view.scope(os::Scope {
            programs: Some(vec!["take".into()]),
            ..os::Scope::default()
        }),
        Err(HostError::Denied)
    ));
    Ok(())
}

#[test]
fn pipe_and_io_limits() -> Result<(), HostError> {
    let os = pipeline()?;
    let input = Options {
        name: "pipe",
        ..Options::default()
    };
    // The sender exits after one write. The receiver rejects the two-byte prefix.
    let small = os.scope(os::Scope {
        limits: os::Limits {
            pipe_bytes: Some(2),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(
        small.command.exec(input)?,
        Receipt {
            status: Status::Failed,
            stdout: vec![],
            stderr: vec![],
            truncated: false,
            fuel: 5,
        }
    );
    let limited = os.scope(os::Scope {
        limits: os::Limits {
            io_bytes: Some(0),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(
        limited.command.exec(input)?,
        Receipt {
            status: Status::Limited,
            stdout: vec![],
            stderr: vec![],
            truncated: false,
            fuel: 2,
        }
    );
    Ok(())
}

#[test]
fn admission_and_limits() -> Result<(), HostError> {
    for name in ["", "fs", "js", "emit"] {
        assert!(matches!(
            Os::create_lite(os::Create::default().programs(vec![
                os::command("emit", |_| Action::Fail),
                os::command(name, |_| Action::Fail),
            ])),
            Err(HostError::Unsupported)
        ));
    }
    let os = Os::create_lite(
        os::Create::default().programs(vec![os::command("emit", |ctx| {
            if ctx.initial {
                Action::Yield
            } else {
                Action::Stdout(vec![42; 2])
            }
        })]),
    )?;
    let input = Options {
        name: "emit",
        ..Options::default()
    };
    assert_eq!(
        os.command.exec(Options {
            name: "sh",
            ..input
        }),
        Err(HostError::NotFound)
    );
    assert_eq!(
        os.command.exec(Options {
            stdin: &vec![0; 256 << 10],
            ..input
        }),
        Err(HostError::Limit)
    );
    let low = os.scope(os::Scope {
        limits: os::Limits {
            fuel: Some(3),
            output_bytes: Some(3),
            ..Default::default()
        },
        ..Default::default()
    })?;
    assert_eq!(
        low.command.exec(input)?,
        Receipt {
            status: Status::Limited,
            stdout: vec![42; 3],
            stderr: vec![],
            truncated: true,
            fuel: 3,
        }
    );
    assert!(matches!(
        low.scope(os::Scope::default().fuel(4)),
        Err(HostError::Limit)
    ));
    let small = low.scope(os::Scope {
        limits: os::Limits {
            memory_bytes: Some(1024),
            ..os::Limits::default()
        },
        ..os::Scope::default()
    })?;
    assert_eq!(small.command.exec(input), Err(HostError::Limit));
    Ok(())
}

#[test]
fn cancellation_precedes_dispatch() -> Result<(), HostError> {
    let os = Os::with_program(os::command("stop", |_| Action::Fail))?;
    let input = Options {
        name: "stop",
        ..Options::default()
    };
    let expected = Receipt {
        status: Status::Cancelled,
        stdout: vec![],
        stderr: vec![],
        truncated: false,
        fuel: 0,
    };
    let mut job = os.command.spawn(input)?;
    assert_eq!(job.cancel()?, &expected);
    assert_eq!(job.wait()?, &expected);
    let mut pending = os.command.spawn(input)?;
    os.close();
    assert_eq!(pending.wait()?, &expected);
    assert_eq!(os.command.exec(input), Err(HostError::Closed));
    Ok(())
}

fn scratch(ctx: Context<'_>) -> Action {
    let Some(step) = ctx.state.first_mut() else {
        return Action::Fail;
    };
    *step += 1;
    let (kind, data) = match (*step, ctx.reply) {
        (1, None) | (4, Some(Reply::Ok([]))) => (FileKind::Read, vec![]),
        (2, Some(Reply::Missing)) => (FileKind::Write, vec![255]),
        (3, Some(Reply::Ok([]))) => (FileKind::Append, vec![0]),
        (5, Some(Reply::Ok(data))) => return Action::Stdout(data.to_vec()),
        (6, None) => return Action::Exit(0),
        (_, Some(Reply::Denied)) => return Action::Exit(*step),
        _ => return Action::Fail,
    };
    Action::File {
        id: u32::from(*step),
        kind,
        path: ctx.args.concat(),
        data,
    }
}

#[test]
fn scratch_is_private_to_one_job() -> Result<(), HostError> {
    let os =
        Os::create_lite(os::Create::default().programs(vec![os::command("scratch", scratch)]))?;
    let input = Options {
        name: "scratch",
        args: &["/tmp/data"],
        ..Options::default()
    };
    // Each invocation must observe Missing before writing, including the second one.
    for _ in 0..2 {
        assert_eq!(
            os.command.exec(input)?,
            Receipt {
                status: Status::Exited(0),
                stdout: vec![255, 0],
                stderr: vec![],
                truncated: false,
                fuel: 6,
            }
        );
    }
    let denied = Receipt {
        status: Status::Exited(2),
        stdout: vec![],
        stderr: vec![],
        truncated: false,
        fuel: 2,
    };
    for path in ["/work/data", "/tmp/a/b", "/tmp/.."] {
        assert_eq!(
            os.command.exec(Options {
                args: &[path],
                ..input
            })?,
            denied
        );
    }
    let read = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/tmp".into()],
            write: vec![],
            ..Default::default()
        }),
        ..os::Scope::default()
    })?;
    let bare = read.scope(os::Scope {
        permissions: Some(Permissions::default()),
        ..os::Scope::default()
    })?;
    assert_eq!(bare.command.exec(input)?, denied);
    assert_eq!(
        read.command.exec(input)?,
        Receipt {
            status: Status::Exited(3),
            fuel: 3,
            ..denied
        }
    );
    assert!(matches!(
        bare.scope(os::Scope {
            permissions: Some(Permissions {
                read: vec!["/tmp".into()],
                write: vec![],
                ..Default::default()
            }),
            ..os::Scope::default()
        }),
        Err(HostError::Denied)
    ));
    Ok(())
}
