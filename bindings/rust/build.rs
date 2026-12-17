//! Compile the sandbox core's static C library from the same checkout.
use std::{
    env,
    io::{self, Write},
    path::PathBuf,
    process::Command,
};

fn main() -> io::Result<()> {
    // A dependent crate's build script owns its image even outside its workspace.
    if cfg!(feature = "external-image") {
        let root = std::fs::canonicalize("../..")?;
        return writeln!(io::stdout(), "cargo:root={}", root.display());
    }
    // Clippy and rustdoc link nothing, so they need no core library, which takes about 2.5
    // minutes to build on two cores. Cargo runs this script for `cargo doc` too and cannot
    // name the command, so a docs-only run sets `DOCS_RS`, as docs.rs does. A later build
    // without either reruns this script.
    let mut stdout = io::stdout().lock();
    writeln!(stdout, "cargo:rerun-if-env-changed=RUSTC_WORKSPACE_WRAPPER")?;
    writeln!(stdout, "cargo:rerun-if-env-changed=DOCS_RS")?;
    drop(stdout);
    let wrapper = env::var_os("RUSTC_WORKSPACE_WRAPPER").map(PathBuf::from);
    if wrapper.is_some_and(|w| w.file_stem().is_some_and(|stem| stem == "clippy-driver")) {
        return Ok(());
    }
    if env::var_os("DOCS_RS").is_some() {
        return Ok(());
    }
    let mut zig = Command::new("zig");
    zig.current_dir("../..").args(["build", "core"]);
    if cfg!(feature = "sqlite") {
        zig.arg("-Dsqlite");
        writeln!(io::stdout(), "cargo:rustc-link-lib=sqlite3")?;
    }
    if cfg!(feature = "intl") {
        zig.arg("-Dintl=true");
    }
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
        zig.args(["-Dcpu=baseline", "-Doptimize=ReleaseSafe"]);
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
        "../../src",
        "../../include/zembed.h",
        "../../build.zig",
        "../../build.zig.zon",
        "../../tools/jsimage.zig",
    ] {
        writeln!(stdout, "cargo:rerun-if-changed={path}")?;
    }
    let status = zig.arg("--prefix").arg(&out).status()?;
    assert!(status.success(), "zig build core failed");
    writeln!(
        stdout,
        "cargo:rustc-link-search=native={}",
        out.join("lib").display()
    )?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembedcore")
}
