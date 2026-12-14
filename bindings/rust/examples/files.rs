//! Search and change private files without starting an interpreter.
use std::io::{self, Write};
use zembed::os::files::{Commit, PatchCommit, Permissions, ScanLimits};
use zembed::{Os, os};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::fs()])
            .files(vec![("/work/price.txt".into(), b"19\n".to_vec())]),
    )?;
    let price = os.fs.read_text("price.txt", None)?;
    let result = os.fs.edit(&price.file, "19", "21", false)?;
    assert!(matches!(result, Commit::Committed { .. }));
    assert_eq!(os.fs.read_file(b"price.txt", None)?, b"21\n");
    let names = os.fs.glob("/work", "*.txt", ScanLimits::default())?;
    assert_eq!(names.paths, ["/work/price.txt"]);
    let hits = os.fs.grep("/work", "21", ScanLimits::default())?;
    assert_eq!(hits.matches.len(), 1);
    let price = os.fs.read_text("price.txt", None)?;
    let result = os.fs.apply_patch(
        "/work",
        &price.file.version,
        "--- a/price.txt\n+++ b/price.txt\n@@ -1,1 +1,1 @@\n-21\n+23\n",
    )?;
    assert!(matches!(result, PatchCommit::Committed { .. }));
    let file = os.fs.open(b"price.txt")?;
    let copy = file.dup()?;
    os.fs.rename(b"price.txt", b"old.txt")?;
    os.fs.rm(b"old.txt")?;
    assert_eq!(file.read(1, None)?, b"2");
    let mut buffer = *b"???";
    assert_eq!(copy.read_into(&mut buffer, Some(0))?, 3);
    assert_eq!(&buffer, b"23\n");
    assert_eq!(file.read_into(&mut [], None)?, 0);
    file.close()?;
    buffer.fill(b'?');
    assert_eq!(copy.read_into(&mut buffer, None)?, 2);
    assert_eq!(copy.read_into(&mut buffer, None)?, 0);
    assert_eq!(&buffer, b"3\n?");
    copy.close()?;

    // Another file separates the pages of the log. Only the fork appends the last byte.
    os.fs.append_file(b"log", &[b'A'; 4096])?;
    os.fs.append_file(b"other", b"B")?;
    os.fs.append_file(b"log", b"C")?;
    let branch = os.fork()?;
    branch.fs.append_file(b"log", b"D")?;
    let log = branch.fs.open(b"log")?;
    assert_eq!(log.read_into(&mut buffer, Some(4095))?, 3);
    assert_eq!(&buffer, b"ACD");
    buffer.fill(b'?');
    assert_eq!(log.read(3, Some(4095))?, b"ACD");
    assert_eq!(os.fs.open(b"log")?.read_into(&mut buffer, Some(4095))?, 2);
    assert_eq!(&buffer, b"AC?");
    transcript()
}

fn transcript() -> Result<(), Box<dyn std::error::Error>> {
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::fs()])
            .files(vec![("/work/a".into(), "猫\n19\n".as_bytes().to_vec())]),
    )?;
    let reader = os.scope(os::Scope {
        permissions: Some(Permissions {
            read: vec!["/work".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    let hits = reader.fs.grep("/work", "19", ScanLimits::default())?;
    let [hit] = hits.matches.as_slice() else {
        return Err("Expected one price.".into());
    };
    let original = reader.fs.read_text(&hit.path, None)?;
    let result = os.fs.apply_patch(
        "/work",
        &original.file.version,
        "--- a/a\n+++ b/a\n@@ -1 +1 @@\n-猫\n+X\n@@ -2 +2 @@\n-20\n+21\n",
    )?;
    let path = hit.path.as_bytes();
    let denied = reader.fs.rm(path) == Err(os::HostError::Denied);
    let file = reader.fs.open(path)?;
    os.fs.rm(path)?;
    let mut buffer = [0; 32];
    let count = file.read_into(&mut buffer, None)?;
    let bytes = buffer.get(..count as usize).ok_or("Invalid read count.")?;
    file.close()?;
    // Wasm has no stdout. Check the same transcript before printing it on native hosts.
    assert_eq!(
        (hit.path.as_str(), hit.line, hit.start_byte, hit.end_byte),
        ("/work/a", 2, 4, 6)
    );
    assert_eq!(result, PatchCommit::NoMatch);
    assert!(denied);
    assert_eq!(bytes, "猫\n19\n".as_bytes());
    writeln!(
        io::stdout(),
        "M2 {}:{}:{}-{} no-match={} denied={denied} unlinked={:?}",
        hit.path,
        hit.line,
        hit.start_byte,
        hit.end_byte,
        result == PatchCommit::NoMatch,
        std::str::from_utf8(bytes)?
    )?;
    Ok(())
}
