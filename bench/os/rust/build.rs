//! Link the standalone Python bridge beside the Rust SDK's native image.
use std::{
    env,
    io::{self, Write},
    process::Command,
};

fn main() -> io::Result<()> {
    let out = env::var("OUT_DIR").map_err(io::Error::other)?;
    let mut log = io::stdout().lock();
    writeln!(log, "cargo:rerun-if-changed=../../../src/python")?;
    let status = Command::new("zig")
        .args([
            "build-lib",
            "../../../src/python/bridge.zig",
            "-OReleaseSafe",
            "-fPIC",
        ])
        .arg(format!("-femit-bin={out}/libpython_bridge.a"))
        .status()?;
    assert!(status.success(), "Python bridge build failed");
    writeln!(log, "cargo:rustc-link-search=native={out}")?;
    writeln!(log, "cargo:rustc-link-lib=static=python_bridge")
}
