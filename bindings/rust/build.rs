//! Compile the native cell and its private bridge from the same checkout.
use std::{
    env,
    io::{self, Write},
    path::PathBuf,
    process::Command,
};

fn recovery(out: &std::path::Path) -> io::Result<()> {
    let mut zig = Command::new("zig");
    zig.current_dir("../..").arg("build-obj");
    if env::var("TARGET").as_deref() == Ok("wasm32-unknown-unknown") {
        zig.args(["-target", "wasm32-freestanding", "-OReleaseSmall"]);
    } else {
        zig.args(["-OReleaseSafe", "-fPIC"]);
    }
    let object = out.join("recovery.o");
    let status = zig
        .args([
            "--dep",
            "kernel",
            "-Mroot=src/recovery/bridge.zig",
            "-Mkernel=src/kernel/root.zig",
        ])
        .arg(format!("-femit-bin={}", object.display()))
        .status()?;
    assert!(status.success(), "zig build-obj recovery failed");
    let status = Command::new("zig")
        .args(["ar", "rcs"])
        .arg(out.join("librecovery.a"))
        .arg(object)
        .status()?;
    assert!(status.success(), "zig ar recovery failed");
    Ok(())
}

fn main() -> io::Result<()> {
    // A dependent crate's build script owns its image even outside its workspace.
    if cfg!(feature = "external-image") {
        let root = std::fs::canonicalize("../..")?;
        return writeln!(io::stdout(), "cargo:root={}", root.display());
    }
    let mut zig = Command::new("zig");
    zig.current_dir("../..").args(["build", "rust"]);
    if cfg!(feature = "node") {
        zig.arg("-Dlib=node");
    } else if cfg!(feature = "web") {
        zig.arg("-Dlib=web");
    }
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
    writeln!(stdout, "cargo:rerun-if-env-changed=ZEMBED_IMAGE_SCRIPTS")?;
    writeln!(stdout, "cargo:rerun-if-env-changed=ZEMBED_IMAGE_CONTRACT")?;
    if let Some(paths) = env::var_os("ZEMBED_IMAGE_SCRIPTS") {
        for path in env::split_paths(&paths) {
            if !path.is_absolute() || !path.is_file() {
                return Err(io::Error::other("expected an absolute image script path"));
            }
            let path = path
                .to_str()
                .filter(|s| !s.contains(['\r', '\n']))
                .ok_or_else(|| io::Error::other("invalid image script path"))?;
            writeln!(stdout, "cargo:rerun-if-changed={path}")?;
            zig.arg(format!("-Dimage-script={path}"));
        }
    }
    if let Some(contract) = env::var_os("ZEMBED_IMAGE_CONTRACT") {
        let contract = contract
            .to_str()
            .ok_or_else(|| io::Error::other("expected a UTF-8 image contract"))?;
        zig.arg(format!("-Dimage-contract={contract}"));
    }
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
    recovery(&out.join("lib"))?;
    writeln!(
        stdout,
        "cargo:rustc-link-search=native={}",
        out.join("lib").display()
    )?;
    writeln!(stdout, "cargo:rustc-link-lib=static=recovery")?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembed")
}
