//! Compile the native cell and its private bridge from the same checkout.
use std::{
    env,
    io::{self, Write},
    path::PathBuf,
    process::Command,
};

fn main() -> io::Result<()> {
    let mut zig = Command::new("zig");
    zig.current_dir("../..").args(["build", "rust"]);
    if env::var("TARGET").as_deref() == Ok("wasm32-unknown-unknown") {
        zig.args(["-Dtarget=wasm32-freestanding", "-Doptimize=ReleaseSmall"]);
    } else {
        assert_eq!(
            env::var_os("HOST"),
            env::var_os("TARGET"),
            "unsupported target"
        );
        zig.arg("-Doptimize=ReleaseSafe");
    }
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
    let status = zig.arg("--prefix").arg(&out).status()?;
    assert!(status.success(), "zig build rust failed");
    writeln!(
        stdout,
        "cargo:rustc-link-search=native={}",
        out.join("lib").display()
    )?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembed")
}
