//! Run source and a private script through the same embedded interpreter.
use zembed::{Os, os};

fn main() -> Result<(), os::HostError> {
    let os = Os::create_lite(
        os::Create::default()
            .programs(vec![os::python(), os::fs()])
            .files(vec![("/work/double.py".into(), b"print(2 * 21)".to_vec())]),
    )?;
    let result = os.py().exec(os::python::Exec {
        source: "import sys\nprint(sys.argv[1], sum([int(s) for s in sys.stdin if s.strip()]))",
        args: &["answer:"],
        stdin: "2\n\n40\n",
        ..Default::default()
    })?;
    assert_eq!(result.code, 0);
    assert_eq!(result.stdout, "answer: 42\n");
    let script = os.py().command(os::python::Command {
        argv: &["python", "double.py"],
        ..Default::default()
    })?;
    assert_eq!(script.code, 0);
    assert_eq!(script.stdout, "42\n");
    Ok(())
}
