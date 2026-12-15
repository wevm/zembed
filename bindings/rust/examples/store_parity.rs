//! Claim the Zig result, advance it and recover the earlier Wasm request.
use std::io::Read;
use zembed::{
    Sandbox,
    sandbox::{
        Create, Store,
        files::{Commit, EditRequest, Version},
    },
};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut key = [0; 32];
    std::io::stdin().read_exact(&mut key)?;
    let sandbox = Sandbox::restore(Create {
        store: Some(Store::sqlite(
            &std::env::args().nth(1).ok_or("database")?,
            &key,
        )?),
        ..Create::default()
    })?;
    let mut file = sandbox.fs.read_text("log", None)?.file;
    let (machine, revision) = file.version.stored().ok_or("missing identity")?;
    assert_eq!(revision, 3);
    file.version = Version::from_stored(machine, 2);
    sandbox.fs.append_file(b"log", b"C")?;
    assert_eq!(
        sandbox.fs.edit_with_request(
            &file,
            "A",
            "B",
            false,
            Some(EditRequest {
                stream: "review",
                sequence: 1
            })
        )?,
        Commit::Committed {
            paths: [b"/work/log".to_vec()],
            version: Version::from_stored(machine, 3)
        }
    );
    Ok(())
}
