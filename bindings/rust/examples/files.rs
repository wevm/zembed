//! Edit one observed file without starting an interpreter, then read its metadata.
use zembed::{Sandbox, sandbox};

fn main() -> Result<(), sandbox::HostError> {
    let sandbox = Sandbox::create_lite(
        sandbox::Create::default()
            .tools(vec![sandbox::fs()])
            .files(vec![("/work/price.txt".into(), b"19".to_vec())]),
    )?;
    let price = sandbox.fs.read_text("price.txt", None)?;
    let result = sandbox.fs.edit(&price.file, "19", "21", false)?;
    assert!(matches!(result, sandbox::files::Commit::Committed { .. }));
    assert_eq!(sandbox.fs.read_file(b"price.txt", None)?, b"21");
    sandbox.fs.mkdir(b"archive", false)?;
    sandbox
        .fs
        .copy_file(b"price.txt", b"archive/price.txt", true)?;
    assert_eq!(sandbox.fs.readdir(b"archive")?, [b"price.txt"]);
    assert_eq!(sandbox.fs.stat(b"archive/price.txt")?.size, 2);
    sandbox.fs.rm(b"archive", true, false)?;
    // The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
    sandbox.fs.chmod(b"price.txt", 0o600)?;
    sandbox.fs.utimes(b"price.txt", 0.0, 1000.0)?;
    sandbox.fs.symlink(b"price.txt", b"latest")?;
    sandbox.fs.link(b"price.txt", b"copy.txt")?;
    let stat = sandbox.fs.stat(b"latest")?;
    assert_eq!(
        (stat.mode, stat.mtime_ms, stat.nlink),
        (0o100_600, 1000.0, 2)
    );
    let link = sandbox.fs.lstat(b"latest")?;
    assert_eq!(link.kind, sandbox::files::FileType::Symlink);
    Ok(())
}
