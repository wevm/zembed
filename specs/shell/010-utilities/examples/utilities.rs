//! Run a private pipeline and remove sort from a child scope.
use zembed::{Os, os};

fn main() -> Result<(), os::HostError> {
    let os = Os::create_lite(os::Create::default().programs(vec![os::fs(), os::sh()]))?;
    let source = "printf '[31,11]' | jq '.[]' | sort -n | cat";
    let result = os.sh.exec(source)?;
    assert_eq!(result.stdout, b"11\n31\n");
    assert_eq!(result.exit_code, 0);
    let view = os.scope(os::Scope {
        programs: Some(vec!["sh".into(), "printf".into(), "jq".into(), "cat".into()]),
        ..Default::default()
    })?;
    assert_eq!(view.sh.exec(source), Err(os::HostError::Denied));
    Ok(())
}
