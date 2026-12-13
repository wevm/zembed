//! Compile the native cell and its private bridge from the same checkout.
use std::{
    env,
    io::{self, Write},
    path::PathBuf,
    process::Command,
};

fn main() -> io::Result<()> {
    assert_eq!(
        env::var_os("HOST"),
        env::var_os("TARGET"),
        "native builds only"
    );
    let out =
        PathBuf::from(env::var_os("OUT_DIR").ok_or_else(|| io::Error::other("missing OUT_DIR"))?);
    let mut stdout = io::stdout().lock();
    for path in [
        "bridge.zig",
        "../../src",
        "../../build.zig",
        "../../build.zig.zon",
        "../../tools/jsimage.zig",
    ] {
        writeln!(stdout, "cargo:rerun-if-changed={path}")?;
    }
    let status = Command::new("zig")
        .current_dir("../..")
        .args(["build", "rust", "-Doptimize=ReleaseSafe", "--prefix"])
        .arg(&out)
        .status()?;
    assert!(status.success(), "zig build rust failed");
    writeln!(
        stdout,
        "cargo:rustc-link-search=native={}",
        out.join("lib").display()
    )?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembed")
}
