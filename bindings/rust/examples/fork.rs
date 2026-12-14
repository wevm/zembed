//! Publish one frozen review and reject a stale review even after a revert.
#[cfg(not(target_arch = "wasm32"))]
use std::io::Write;
use zembed::os::files::{Apply, Entry, Mode, Permissions};
use zembed::{Os, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create_lite(os::Create::default().programs(vec![os::fs()]))?;
    os.fs.write_file(b"note", b"A", Mode::Create)?;
    let branch = os.fork()?;
    let bare = branch.scope(os::Scope {
        permissions: Some(Permissions::default()),
        ..Default::default()
    })?;
    assert_eq!(bare.fs.read_file(b"note", None), Err(os::HostError::Denied));
    assert_eq!(
        bare.fs.append_file(b"note", b"Z"),
        Err(os::HostError::Denied)
    );
    assert!(matches!(
        branch.scope(os::Scope::default().tools(vec!["price".into()])),
        Err(os::HostError::Denied)
    ));
    branch.fs.write_file(b"note", b"X", Mode::Replace)?;
    let changes = branch.diff()?;
    branch.fs.write_file(b"note", b"Y", Mode::Replace)?;
    let later = branch.diff()?;
    assert_eq!(
        changes.entries,
        [Entry {
            path: b"/work/note".to_vec(),
            before: Some(b"A".to_vec()),
            after: Some(b"X".to_vec()),
        }]
    );
    assert_eq!(branch.fs.read_file(b"note", None)?, b"Y");
    branch.close();
    assert!(matches!(os.apply(&changes)?, Apply::Committed { .. }));
    let observed = os.fs.read_text("note", None)?.text;
    assert_eq!(observed, "X");
    #[cfg(not(target_arch = "wasm32"))]
    writeln!(std::io::stdout(), "{observed}")?;
    os.fs.write_file(b"note", b"A", Mode::Replace)?;
    assert_eq!(os.apply(&later)?, Apply::Conflict);
    assert_eq!(os.fs.read_file(b"note", None)?, b"A");
    let moved = os.fork()?;
    moved.fs.rename(b"note", b"a")?;
    let review = moved.diff()?;
    let [_, removed] = review.entries.as_slice() else {
        return Err(os::HostError::Unsupported.into());
    };
    assert_eq!(removed.before.as_deref(), Some(&b"A"[..]));
    assert_eq!(removed.after, None);
    let file = os.fs.open(b"note")?;
    assert_eq!(os.apply(&review), Err(os::HostError::Unsupported));
    assert_eq!(file.read(1, None)?, b"A");
    file.close()?;
    assert!(matches!(os.apply(&review)?, Apply::Committed { .. }));
    assert_eq!(os.fs.read_file(b"note", None), Err(os::HostError::NotFound));
    assert_eq!(os.fs.read_file(b"a", None)?, b"A");
    Ok(())
}
