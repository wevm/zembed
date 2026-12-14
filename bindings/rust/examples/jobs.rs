//! Run a trusted command without a shell or host process.
use std::io::{self, Write};
use zembed::{
    Os,
    os::{
        self,
        jobs::{Action, Options, Status},
    },
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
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
