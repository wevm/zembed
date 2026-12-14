//! Run one private workspace operation per process and return only the raw log.
use std::io::{self, Write};
use zembed::os::files::Permissions;
use zembed::{Os, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = std::env::args().skip(1);
    let mode = args.next().ok_or("missing operation")?;
    let prior = args.next();
    if args.next().is_some() {
        return Err("too many arguments".into());
    }

    let mut programs = vec![os::fs(), os::sh()];
    let mut files = Vec::new();
    match mode.as_str() {
        "calculate" => {
            programs.push(os::python());
            files.push(("/work/input.json".into(), b"[31,11]".to_vec()));
        }
        "peer" | "read" if prior.is_some() => {}
        _ => return Err("expected calculate [priorLog], read priorLog or peer priorLog".into()),
    }
    if let Some(log) = prior {
        files.push(("/work/log".into(), log.into_bytes()));
    }
    let os = Os::create_lite(os::Create::default().programs(programs).files(files))?;
    if mode == "calculate" {
        append_total(&os)?;
    } else if mode == "peer" {
        os.fs.append_file(b"log", b"B")?;
    }

    let reader = os.scope(os::Scope {
        programs: Some(["fs", "sh", "cat"].map(String::from).into()),
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let receipt = reader.sh.exec("cat log")?;
    assert_eq!(receipt.exit_code, 0);
    assert!(receipt.stderr.is_empty());
    io::stdout().write_all(&receipt.stdout)?;
    Ok(())
}

fn append_total(os: &Os) -> Result<(), os::HostError> {
    let worker = os.scope(os::Scope {
        programs: Some(["fs", "sh", "jq", "sort", "py"].map(String::from).into()),
        ..Default::default()
    })?;
    let sorted = worker
        .sh
        .exec(include_str!("../../../transfer.sh").trim_end())?;
    assert_eq!(sorted.exit_code, 0);
    assert!(sorted.stderr.is_empty());
    assert!(sorted.stdout.is_empty());
    assert_eq!(worker.fs.read_file(b"numbers", None)?, b"11\n31\n");
    let result = worker.py().exec(os::python::Exec {
        source: include_str!("../../../transfer.py"),
        ..Default::default()
    })?;
    assert!(result.stderr.is_empty());
    assert!(result.stdout.is_empty());
    assert_eq!(result.code, 0);
    Ok(())
}
