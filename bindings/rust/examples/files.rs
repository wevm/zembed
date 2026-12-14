//! Edit one observed file without starting an interpreter.
use zembed::{Os, os};

fn main() -> Result<(), os::HostError> {
    let os = Os::create(os::Create {
        files: vec![("/work/price.txt".into(), b"19".to_vec())],
        programs: vec![os::fs()],
        ..Default::default()
    })?;
    let price = os.fs.read_text("price.txt", None)?;
    let result = os.fs.edit(&price.file, "19", "21", false)?;
    assert!(matches!(result, os::files::Commit::Committed { .. }));
    assert_eq!(os.fs.read_file(b"price.txt", None)?, b"21");
    Ok(())
}
