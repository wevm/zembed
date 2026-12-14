//! Select numeric packages without granting file access, then save one private plot.
use zembed::{Os, os, os::python::Exec};

fn main() -> Result<(), os::HostError> {
    let os = Os::create_lite(os::Create::default().programs(vec![os::python(), os::fs()]))?;
    let compute = os.scope(os::Scope {
        programs: Some(vec!["py".into()]),
        limits: os::Limits {
            fuel: Some(100_000),
            ..Default::default()
        },
        ..Default::default()
    })?;
    let source = "import numpy as np
import pandas as pd
print(np.dot([2, 5], [6, 6]))
data = pd.DataFrame({'k':['b','a','b'], 'v':[2,7,8]})
print(data.groupby('k').sum().to_dict())";
    let result = compute.py().exec(Exec {
        source,
        packages: &["numpy", "pandas"],
        ..Default::default()
    })?;
    assert_eq!(result.code, 0);
    assert_eq!(result.stdout, "42\n{'v': {'a': 7, 'b': 10}}\n");
    assert_eq!(
        compute.py().exec(Exec {
            source,
            fuel: Some(100_001),
            ..Default::default()
        }),
        Err(os::HostError::Limit)
    );
    assert_eq!(compute.py().exec(source)?.stderr, "ModuleNotFoundError\n");
    for source in [
        "print(open('secret').read())",
        "import os",
        "import socket",
        "import subprocess",
    ] {
        let refusal = compute.py().exec(Exec {
            source,
            packages: &["numpy", "pandas", "matplotlib"],
            ..Default::default()
        })?;
        assert_eq!(refusal.stderr, "PermissionError\n");
        assert!(refusal.stdout.is_empty());
    }

    let plot = || Exec {
        source: "import matplotlib.pyplot as plt
plt.plot([0,1,2], [2,5,3])
plt.savefig('line.svg')",
        packages: &["matplotlib"],
        ..Default::default()
    };
    assert_eq!(compute.py().exec(plot())?.stderr, "PermissionError\n");
    let writer = os.scope(os::Scope {
        permissions: Some(os::files::Permissions {
            write: vec!["/work/line.svg".into()],
            ..Default::default()
        }),
        ..Default::default()
    })?;
    assert_eq!(writer.py().exec(plot())?.code, 0);
    assert!(os.fs.read_file(b"line.svg", None)?.starts_with(b"<svg "));
    print!("{}", result.stdout);
    Ok(())
}
