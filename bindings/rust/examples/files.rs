//! Edit one observed file without starting an interpreter.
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
    Ok(())
}
