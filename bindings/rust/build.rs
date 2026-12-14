//! Compile the native cell and Python bridges from the same checkout.
use std::{
    env,
    io::{self, Write},
    path::{Path, PathBuf},
    process::Command,
};

fn main() -> io::Result<()> {
    // A dependent crate's build script owns its image even outside its workspace.
    if cfg!(feature = "external-image") {
        let root = std::fs::canonicalize("../..")?;
        return writeln!(io::stdout(), "cargo:root={}", root.display());
    }
    let mut zig = Command::new("zig");
    zig.current_dir("../..").args(["build", "rust"]);
    if cfg!(feature = "sqlite") {
        zig.arg("-Dsqlite");
        writeln!(io::stdout(), "cargo:rustc-link-lib=sqlite3")?;
    }
    if cfg!(feature = "node") {
        zig.arg("-Dlib=node");
    } else if cfg!(feature = "web") {
        zig.arg("-Dlib=web");
    }
    let wasm = env::var("TARGET").as_deref() == Ok("wasm32-unknown-unknown");
    if wasm {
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
        "../../tools/dictionary.zig",
        "../../tools/jsimage.zig",
    ] {
        writeln!(stdout, "cargo:rerun-if-changed={path}")?;
    }
    let status = zig.arg("--prefix").arg(&out).status()?;
    assert!(status.success(), "zig build rust failed");
    let lib = out.join("lib");
    build_python(&lib, wasm)?;
    writeln!(stdout, "cargo:rustc-link-search=native={}", lib.display())?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembed_python")?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembed")
}

fn build_python(lib: &Path, wasm: bool) -> io::Result<()> {
    let mut zig = Command::new("zig");
    zig.args([
        "build-lib",
        "../../src/python/bridge.zig",
        "-ffunction-sections",
    ]);
    if wasm {
        zig.args(["-target", "wasm32-freestanding", "-OReleaseSmall"]);
    } else {
        zig.args(["-fPIC", "-OReleaseSafe"]);
    }
    let status = zig
        .arg(format!("-femit-bin={}/libzembed_python.a", lib.display()))
        .status()?;
    assert!(status.success(), "zig build-lib for Python failed");
    Ok(())
}
