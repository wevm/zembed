//! Inspect before dispatch and share the result with the private filesystem.
use zembed::{Os, os};

fn main() -> Result<(), os::HostError> {
    let os =
        Os::create_lite(os::Create::default().programs(vec![os::fs(), os::sh(), os::python()]))?;
    let source = "printf A >> log; python3 -c 'print(open(\"log\").read())'";
    assert!(os.sh.inspect(source)?.supported);
    let result = os.sh.exec(source)?;
    assert_eq!(result.exit_code, 0);
    assert_eq!(result.stdout, b"A\n");
    assert_eq!(os.fs.read_text("log", None)?.text, "A");
    let cleanup = os.sh.exec("ls .; rm -f log; ls .")?;
    assert_eq!(cleanup.stdout, b"log\n");
    Ok(())
}
