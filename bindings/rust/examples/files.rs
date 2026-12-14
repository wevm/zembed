//! Edit one observed file without starting an interpreter.
use zembed::{Os, os};

fn main() -> Result<(), os::HostError> {
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::fs()])
            .files(vec![("/work/price.txt".into(), b"19".to_vec())]),
    )?;
    let price = os.fs.read_text("price.txt", None)?;
    let result = os.fs.edit(&price.file, "19", "21", false)?;
    assert!(matches!(result, os::files::Commit::Committed { .. }));
    assert_eq!(os.fs.read_file(b"price.txt", None)?, b"21");
    Ok(())
}
