//! Check inherited Python limits and shared file grants across Python, shell and direct calls.
use super::Result;
use std::{
    io::Write,
    pin::pin,
    task::{Context, Poll, Waker},
};
use zembed::os::{
    HostError, Limits, Scope, View,
    files::{Grep, Match, Permissions, ScanLimits},
    python, shell,
};

pub(super) fn check(owner: &View, out: &mut impl Write) -> Result<()> {
    let parent = owner.scope(Scope {
        programs: Some(vec!["fs".into(), "py".into()]),
        permissions: Some(Permissions {
            read: vec!["/work/a".into()],
            ..Default::default()
        }),
        limits: Limits {
            fuel: Some(100_000),
            memory_bytes: Some(32 << 20),
            ..Default::default()
        },
        ..Default::default()
    })?;
    let reader = parent.scope(Scope::default())?;
    inherited(&reader)?;
    writeln!(out, "py=ABC\npy-files=denied\npy-limits=bounded")?;
    let writer = combined(owner, out)?;
    m2(&writer, &reader)?;
    assert_eq!(owner.fs.read_file(b"/work/a/log", None)?, b"ABCD");
    assert_eq!(owner.fs.read_file(b"/work/a2/log", None)?, b"other");
    writeln!(out, "m2=/work/a/log:1-3\nm2-cross=denied")?;
    Ok(())
}

fn inherited(reader: &View) -> Result<()> {
    let read = "print(open('/work/a/log').read())";
    assert_eq!(
        reader.py().exec(python::Exec {
            fuel: Some(100_001),
            ..read.into()
        }),
        Err(HostError::Limit)
    );
    assert!(matches!(
        reader.scope(Scope {
            limits: Limits {
                memory_bytes: Some((32 << 20) + 1),
                ..Default::default()
            },
            ..Default::default()
        }),
        Err(HostError::Limit)
    ));
    assert_eq!(reader.sh.exec("cat /work/a/log"), Err(HostError::Denied));
    assert_eq!(
        pin!(reader.js.exec("text(1)")).poll(&mut Context::from_waker(Waker::noop())),
        Poll::Ready(Err(HostError::Denied))
    );
    let isolated = reader.scope(only("py"))?;
    assert!(matches!(isolated.scope(only("fs")), Err(HostError::Denied)));
    for (view, source) in [
        (&isolated, read),
        (reader, "print(open('/work/a2/log').read())"),
        (
            reader,
            "with open('/work/a/log', 'a') as f:\n    f.write('X')",
        ),
    ] {
        assert_eq!(
            view.py().exec(source)?,
            python::Output {
                code: 1,
                stdout: String::new(),
                stderr: "PermissionError\n".into(),
            }
        );
    }
    let result = reader.py().exec(python::Exec {
        fuel: Some(100_000),
        ..read.into()
    })?;
    assert_eq!(result.code, 0);
    assert_eq!(result.stderr, "");
    assert_eq!(result.stdout, "ABC\n");
    Ok(())
}

fn only(program: &str) -> Scope {
    Scope {
        programs: Some(vec![program.into()]),
        ..Default::default()
    }
}

fn combined(owner: &View, out: &mut impl Write) -> Result<View> {
    let writer = owner.scope(Scope {
        cwd: Some("/work/a".into()),
        permissions: Some(Permissions {
            read: vec!["/work/a".into()],
            write: vec!["/work/a/log".into()],
            ..Default::default()
        }),
        programs: Some(["fs", "py", "sh", "cat"].map(String::from).into()),
        tools: Some(vec![]),
        ..Default::default()
    })?;
    let append = "with open('log', 'a') as f:\n    f.write('D')";
    assert_eq!(
        writer.py().exec(append)?,
        python::Output {
            code: 0,
            stdout: String::new(),
            stderr: String::new(),
        }
    );
    assert_eq!(
        writer.sh.exec("cat log")?,
        shell::Output {
            exit_code: 0,
            stdout: b"ABCD".to_vec(),
            stderr: vec![],
        }
    );
    writeln!(out, "combined=ABCD")?;
    let child = writer.scope(only("fs"))?;
    assert_eq!(child.py().exec(append), Err(HostError::Denied));
    assert!(matches!(child.scope(only("py")), Err(HostError::Denied)));
    writeln!(out, "py-drop=denied")?;
    Ok(writer)
}

fn m2(writer: &View, reader: &View) -> Result<()> {
    assert_eq!(
        writer.fs.grep("/work/a", "BC", ScanLimits::default())?,
        Grep {
            matches: vec![Match {
                path: "/work/a/log".into(),
                line: 1,
                start_byte: 1,
                end_byte: 3,
            }],
            truncated: false,
        }
    );
    assert_eq!(
        writer.fs.grep("/work", "BC", ScanLimits::default()),
        Err(HostError::Denied)
    );
    let sibling = b"/work/a2/log";
    assert!(matches!(writer.fs.open(sibling), Err(HostError::Denied)));
    assert_eq!(writer.fs.rename(b"log", sibling), Err(HostError::Denied));
    assert_eq!(reader.fs.rm(b"/work/a/log"), Err(HostError::Denied));
    Ok(())
}
