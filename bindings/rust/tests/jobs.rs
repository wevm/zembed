//! Drive direct commands and pipelines through the public machine and native scheduler.
use zembed::{
    Os,
    os::{
        self, HostError,
        files::Permissions,
        jobs::{Action, Context, FileKind, Invocation, Options, Receipt, Reply, Status},
    },
};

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
            net: vec![],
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
                net: vec![],
            }),
            ..os::Scope::default()
        }),
        Err(HostError::Denied)
    ));
    Ok(())
}
