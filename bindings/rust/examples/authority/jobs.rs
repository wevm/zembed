//! Check authority across a pipeline and the boundary between jobs.
use std::io::{self, Write};
use zembed::{
    Os,
    os::{
        self, HostError, Limits, Scope,
        files::Permissions,
        jobs::{Action, Context, FileKind, Invocation, Options, Receipt, Reply, Status},
    },
};

const PATH: &str = "/tmp/mark";

fn mark(ctx: &Context<'_>) -> Action {
    match ctx.reply {
        None if ctx.initial => Action::File {
            id: 1,
            kind: FileKind::Read,
            path: ctx.args.first().copied().unwrap_or(PATH).into(),
            data: vec![],
        },
        Some(Reply::Missing) => Action::File {
            id: 2,
            kind: FileKind::Write,
            path: PATH.into(),
            data: vec![7],
        },
        Some(Reply::Denied) => Action::Exit(13),
        Some(Reply::Ok([])) => Action::Exit(0),
        _ => Action::Fail,
    }
}

fn probe(ctx: &Context<'_>) -> Action {
    match ctx.reply {
        None if ctx.initial => Action::Pipeline(vec![Invocation {
            name: "mark".into(),
            ..Invocation::default()
        }]),
        None if ctx.code != 0 => Action::Exit(ctx.code),
        None => Action::File {
            id: 1,
            kind: FileKind::Read,
            path: PATH.into(),
            data: vec![],
        },
        Some(Reply::Ok([byte])) => Action::Exit(*byte),
        _ => Action::Fail,
    }
}

fn empty(status: Status, fuel: u64) -> Receipt {
    Receipt {
        status,
        stdout: vec![],
        stderr: vec![],
        truncated: false,
        fuel,
    }
}

fn check() -> Result<(), HostError> {
    let os = Os::create_lite(os::Create::default().programs(vec![
        os::command("mark", |ctx| mark(&ctx)),
        os::command("probe", |ctx| probe(&ctx)),
    ]))?;
    let view = os.scope(Scope {
        limits: Limits {
            fuel: Some(6),
            io_bytes: Some(2),
            ..Limits::default()
        },
        permissions: Some(Permissions {
            read: vec!["/tmp".into()],
            write: vec!["/tmp".into()],
            ..Default::default()
        }),
        programs: Some(vec!["mark".into(), "probe".into()]),
        ..Scope::default()
    })?;
    let input = Options {
        name: "probe",
        ..Options::default()
    };
    let direct = Options {
        name: "mark",
        ..input
    };
    let restricted = view
        .scope(Scope {
            programs: Some(vec!["probe".into()]),
            ..Scope::default()
        })?
        .scope(Scope::default())?;
    assert_eq!(view.command.exec(direct)?, empty(Status::Exited(0), 3));
    let external = Options {
        args: &["/work/log"],
        ..direct
    };
    assert_eq!(os.command.exec(external)?, empty(Status::Exited(13), 2));
    assert!(matches!(
        restricted.command.spawn(direct),
        Err(HostError::Denied)
    ));
    assert_eq!(restricted.command.exec(input)?, empty(Status::Failed, 1));

    // Only the child in this job can supply the mark. Each process takes three steps.
    let inherited = view.scope(Scope::default())?;
    assert_eq!(inherited.command.exec(input)?, empty(Status::Exited(7), 6));
    let bare = view
        .scope(Scope {
            permissions: Some(Permissions::default()),
            ..Scope::default()
        })?
        .scope(Scope::default())?;
    assert_eq!(bare.command.exec(input)?, empty(Status::Exited(13), 4));

    // The child writes one byte and the parent reads one. Neither alone exceeds either cap.
    let mut io = Scope::default();
    io.limits.io_bytes = Some(1);
    for scope in [Scope::default().fuel(5), io] {
        let low = view.scope(scope)?.scope(Scope::default())?;
        assert_eq!(low.command.exec(input)?, empty(Status::Limited, 5));
    }
    Ok(())
}

pub(super) fn run() -> io::Result<()> {
    check().map_err(io::Error::other)?;
    let mut out = io::stdout().lock();
    writeln!(out, "command allow=0 deny=denied child=failed:1")?;
    writeln!(out, "scratch private=7:6 none=13:4")?;
    writeln!(out, "pipeline fuel=5:limited io=1:limited")
}
