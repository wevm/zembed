//! Append, read and replace a file under one shell claim on `/w`.
#[path = "mounts/worker.rs"]
mod worker;

use std::{io::Write, sync::Arc};
use zembed::{
    Os, os,
    os::mount::{Grants, Mount, Worker},
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let worker = Arc::new(worker::Workspace::default());
    let os = Os::create_lite(os::Create {
        programs: vec![os::fs(), os::sh()],
        mount: Some(Mount {
            binding: worker.binding(),
            worker,
            grants: Grants {
                read: true,
                write: true,
                max_bytes: 1024,
            },
        }),
        ..Default::default()
    })?;
    // Append creates the file. Replacement requires an existing revision.
    let source = "printf A >> /w/a; cat /w/a; printf B > /w/a; cat /w/a";
    let result = os.sh.exec(source)?;
    assert_eq!(result.stdout, b"AB");
    assert_eq!(result.exit_code, 0);
    writeln!(
        std::io::stdout(),
        "{}",
        std::str::from_utf8(&result.stdout)?
    )?;
    Ok(())
}
