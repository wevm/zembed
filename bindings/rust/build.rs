//! Links the runtime core's static C library. A released crate downloads the library its
//! release published for the Cargo target and checks it against the SHA-256 in
//! `cores.sha256`. A checkout without a pinned library builds the core from source with Zig.
//!
//! `ZEMBED_LIB_DIR` names a directory that already holds the release's files, for offline and
//! vendored builds, and `ZEMBED_BUILD=source` forces a build from source. A build from source
//! for the host compiles `ReleaseSafe`, as released, unless `ZEMBED_CORE_OPTIMIZE` names another
//! Zig mode. A checksum or target mismatch fails the build, and no path falls back to another.
use std::{
    env, fs,
    io::{self, Write},
    path::{Path, PathBuf},
    process::Command,
};

/// The release downloads, one directory per tag.
const RELEASES: &str = "https://github.com/wevm/zembed/releases/download";

fn main() {
    // Cargo prints a build script's stderr when it fails, so the plain message reaches the user.
    if let Err(error) = run() {
        let _ = writeln!(io::stderr(), "error: {error}");
        std::process::exit(1);
    }
}

fn run() -> io::Result<()> {
    // A dependent crate's build script owns its image even outside its workspace.
    if cfg!(feature = "external-image") {
        let root = fs::canonicalize("../..")
            .map_err(|e| io::Error::other(format!("external-image needs a checkout: {e}")))?;
        return writeln!(io::stdout(), "cargo:root={}", root.display());
    }
    // Clippy and rustdoc link nothing, so they need no core library, which takes about 2.5
    // minutes to build on two cores. Cargo runs this script for `cargo doc` too and cannot
    // name the command, so a docs-only run sets `DOCS_RS`, as docs.rs does. A later build
    // without either reruns this script.
    let mut stdout = io::stdout().lock();
    for name in [
        "RUSTC_WORKSPACE_WRAPPER",
        "DOCS_RS",
        "ZEMBED_LIB_DIR",
        "ZEMBED_BUILD",
        "ZEMBED_CORE_OPTIMIZE",
        "ZEMBED_IMAGE_SCRIPTS",
        "ZEMBED_IMAGE_CONTRACT",
    ] {
        writeln!(stdout, "cargo:rerun-if-env-changed={name}")?;
    }
    writeln!(stdout, "cargo:rerun-if-changed=cores.sha256")?;
    drop(stdout);
    let wrapper = env::var_os("RUSTC_WORKSPACE_WRAPPER").map(PathBuf::from);
    if wrapper.is_some_and(|w| w.file_stem().is_some_and(|stem| stem == "clippy-driver")) {
        return Ok(());
    }
    if env::var_os("DOCS_RS").is_some() {
        return Ok(());
    }
    let target = env::var("TARGET").map_err(|e| io::Error::other(format!("TARGET: {e}")))?;
    let out = PathBuf::from(env::var_os("OUT_DIR").ok_or_else(|| io::Error::other("OUT_DIR"))?);
    let checkout = Path::new("../../build.zig").is_file();
    match choose(&target, checkout)? {
        Source::Prebuilt { asset, sum } => prebuilt(&target, &asset, &sum, &out),
        Source::Zig => from_source(&target, &out),
    }
}

/// Where the core library comes from.
enum Source {
    /// The release file `asset`, whose SHA-256 is `sum`.
    Prebuilt { asset: String, sum: String },
    /// A build from this checkout's sources with Zig.
    Zig,
}

/// Picks the prebuilt library pinned for `target` and the enabled features, or a build from
/// source when asked, when the build needs one, or inside a checkout without a pin.
fn choose(target: &str, checkout: bool) -> io::Result<Source> {
    let mode = env::var("ZEMBED_BUILD").unwrap_or_default();
    let needs_source = if cfg!(feature = "sqlite") {
        Some("the sqlite feature links the system's SQLite")
    } else if target == "wasm32-unknown-unknown" {
        Some("wasm32-unknown-unknown links a core built for its host")
    } else if env::var_os("ZEMBED_IMAGE_SCRIPTS").is_some()
        || env::var_os("ZEMBED_IMAGE_CONTRACT").is_some()
    {
        Some("ZEMBED_IMAGE_SCRIPTS and ZEMBED_IMAGE_CONTRACT build a custom image")
    } else {
        None
    };
    let asset = asset_name(target);
    let pinned = if needs_source.is_some() || mode == "source" {
        None
    } else {
        pin(&asset)?
    };
    match (mode.as_str(), pinned) {
        ("" | "prebuilt", Some(sum)) => Ok(Source::Prebuilt { asset, sum }),
        ("source", _) | ("", None) if checkout => Ok(Source::Zig),
        ("" | "prebuilt" | "source", _) => {
            let reason = needs_source.map_or_else(
                || format!("this release publishes no core library named {asset}"),
                str::to_string,
            );
            Err(io::Error::other(format!(
                "zembed {} has no prebuilt core for target {target}: {reason}. Build from a \
                 checkout of https://github.com/wevm/zembed with Zig 0.17.1 on PATH, or \
                 use a target and feature set that cores.sha256 lists.",
                env!("CARGO_PKG_VERSION"),
            )))
        }
        (other, _) => Err(io::Error::other(format!(
            "ZEMBED_BUILD={other} is not one of prebuilt or source"
        ))),
    }
}

/// The release file of the core for `target` and the enabled image features, such as
/// `zembedcore-v0.34.1-aarch64-apple-darwin-node-intl.a`.
fn asset_name(target: &str) -> String {
    let lib = if cfg!(feature = "node") {
        "node"
    } else if cfg!(feature = "web") {
        "web"
    } else {
        "esnext"
    };
    let intl = if cfg!(feature = "intl") { "-intl" } else { "" };
    let ext = if target.ends_with("-msvc") {
        "lib"
    } else {
        "a"
    };
    format!(
        "zembedcore-v{}-{target}-{lib}{intl}.{ext}",
        env!("CARGO_PKG_VERSION")
    )
}

/// Returns the SHA-256 that `cores.sha256` pins for `asset`, in lowercase hex.
fn pin(asset: &str) -> io::Result<Option<String>> {
    let text = fs::read_to_string("cores.sha256")?;
    for line in text.lines() {
        let Some((sum, name)) = line.split_once("  ") else {
            continue;
        };
        if name == asset {
            let valid = sum.len() == 64 && sum.bytes().all(|b| b.is_ascii_hexdigit());
            if !valid {
                return Err(io::Error::other(format!(
                    "cores.sha256: bad sum for {asset}"
                )));
            }
            return Ok(Some(sum.to_ascii_lowercase()));
        }
    }
    Ok(None)
}

/// Fetches `asset` from `ZEMBED_LIB_DIR` or the release, checks its checksum and target, and
/// links it.
fn prebuilt(target: &str, asset: &str, sum: &str, out: &Path) -> io::Result<()> {
    let lib_dir = out.join("lib");
    fs::create_dir_all(&lib_dir)?;
    let url = format!("{RELEASES}/v{}/{asset}", env!("CARGO_PKG_VERSION"));
    let bytes = if let Some(dir) = env::var_os("ZEMBED_LIB_DIR") {
        let path = Path::new(&dir).join(asset);
        fs::read(&path).map_err(|e| {
            io::Error::other(format!(
                "ZEMBED_LIB_DIR holds no {asset} ({e}). Download it from {url}."
            ))
        })?
    } else {
        download(&url, &lib_dir.join(format!("{asset}.part")))?
    };
    let found = hex(&sha256(&bytes));
    if found != sum {
        return Err(io::Error::other(format!(
            "checksum mismatch for {asset}: cores.sha256 pins {sum}, the file has {found}. \
             Delete the file and download it again from {url}."
        )));
    }
    let expected = Object::of_target(target);
    let actual = Object::of_archive(&bytes);
    if actual != Some(expected) {
        return Err(io::Error::other(format!(
            "{asset} holds a library for {}, not {target} ({})",
            actual.map_or("no known target", Object::name),
            expected.name(),
        )));
    }
    let file = if target.ends_with("-msvc") {
        "zembedcore.lib"
    } else {
        "libzembedcore.a"
    };
    fs::write(lib_dir.join(file), &bytes)?;
    let mut stdout = io::stdout().lock();
    writeln!(
        stdout,
        "cargo:rustc-link-search=native={}",
        lib_dir.display()
    )?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembedcore")?;
    link_system(target, &mut stdout)
}

/// Links the system libraries the core calls: Windows takes entropy from advapi32.
fn link_system(target: &str, stdout: &mut impl Write) -> io::Result<()> {
    if target.contains("-windows-") {
        writeln!(stdout, "cargo:rustc-link-lib=advapi32")?;
    }
    Ok(())
}

/// Downloads `url` through `curl` into `part` and returns its bytes.
fn download(url: &str, part: &Path) -> io::Result<Vec<u8>> {
    let status = Command::new("curl")
        .args(["--fail", "--location", "--silent", "--show-error"])
        .args(["--retry", "3", "--output"])
        .arg(part)
        .arg(url)
        .status()
        .map_err(|e| {
            io::Error::other(format!(
                "could not run curl to download {url} ({e}). Download it and set \
                 ZEMBED_LIB_DIR to its directory."
            ))
        })?;
    if !status.success() {
        return Err(io::Error::other(format!(
            "could not download {url} ({status}). For an offline build, download it and set \
             ZEMBED_LIB_DIR to its directory."
        )));
    }
    let bytes = fs::read(part)?;
    fs::remove_file(part)?;
    Ok(bytes)
}

/// The object format and architecture of a static library's members.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Object {
    ElfX64,
    ElfArm64,
    MachX64,
    MachArm64,
    CoffX64,
    CoffArm64,
}

impl Object {
    /// The objects a library for the Rust target `target` holds.
    fn of_target(target: &str) -> Self {
        let arm = target.starts_with("aarch64");
        if target.contains("-apple-") {
            if arm { Self::MachArm64 } else { Self::MachX64 }
        } else if target.contains("-windows-") {
            if arm { Self::CoffArm64 } else { Self::CoffX64 }
        } else if arm {
            Self::ElfArm64
        } else {
            Self::ElfX64
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::ElfX64 => "ELF x86_64",
            Self::ElfArm64 => "ELF aarch64",
            Self::MachX64 => "Mach-O x86_64",
            Self::MachArm64 => "Mach-O arm64",
            Self::CoffX64 => "COFF x64",
            Self::CoffArm64 => "COFF arm64",
        }
    }

    /// Classifies one member's bytes, or returns `None` for a symbol table or another format.
    fn of_member(data: &[u8]) -> Option<Self> {
        let half = |bytes: Option<&[u8]>| bytes?.try_into().ok().map(u16::from_le_bytes);
        let word = |bytes: Option<&[u8]>| bytes?.try_into().ok().map(u32::from_le_bytes);
        if data.starts_with(b"\x7fELF") {
            return match half(data.get(18..20))? {
                62 => Some(Self::ElfX64),
                183 => Some(Self::ElfArm64),
                _ => None,
            };
        }
        if word(data.get(..4))? == 0xfeed_facf {
            return match word(data.get(4..8))? {
                0x0100_0007 => Some(Self::MachX64),
                0x0100_000c => Some(Self::MachArm64),
                _ => None,
            };
        }
        match half(data.get(..2))? {
            0x8664 => Some(Self::CoffX64),
            0xaa64 => Some(Self::CoffArm64),
            _ => None,
        }
    }

    /// Classifies the first object member of an `ar` archive.
    fn of_archive(bytes: &[u8]) -> Option<Self> {
        let mut rest = bytes.strip_prefix(b"!<arch>\n")?;
        // Each member takes its 60-byte header and at least one byte, so the loop ends.
        while let Some(header) = rest.get(..60) {
            let name = std::str::from_utf8(header.get(..16)?).ok()?.trim_end();
            let size = std::str::from_utf8(header.get(48..58)?).ok()?.trim();
            let size = usize::try_from(size.parse::<u32>().ok()?).ok()?;
            let data = rest.get(60..60 + size)?;
            // A BSD archive stores a long name, `#1/N`, in the first N bytes of the data.
            let skip = name
                .strip_prefix("#1/")
                .and_then(|n| n.parse().ok())
                .unwrap_or(0);
            let member = data.get(skip..)?;
            let table = name == "/" || name == "//" || name.contains("__.SYMDEF");
            if let Some(object) = (!table).then(|| Self::of_member(member)).flatten() {
                return Some(object);
            }
            rest = rest.get(60 + size + size % 2..).unwrap_or_default();
        }
        None
    }
}

/// The SHA-256 digest of `data` (FIPS 180-4).
#[expect(
    clippy::many_single_char_names,
    reason = "FIPS 180-4 names the working variables a to h"
)]
fn sha256(data: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a_2f98,
        0x7137_4491,
        0xb5c0_fbcf,
        0xe9b5_dba5,
        0x3956_c25b,
        0x59f1_11f1,
        0x923f_82a4,
        0xab1c_5ed5,
        0xd807_aa98,
        0x1283_5b01,
        0x2431_85be,
        0x550c_7dc3,
        0x72be_5d74,
        0x80de_b1fe,
        0x9bdc_06a7,
        0xc19b_f174,
        0xe49b_69c1,
        0xefbe_4786,
        0x0fc1_9dc6,
        0x240c_a1cc,
        0x2de9_2c6f,
        0x4a74_84aa,
        0x5cb0_a9dc,
        0x76f9_88da,
        0x983e_5152,
        0xa831_c66d,
        0xb003_27c8,
        0xbf59_7fc7,
        0xc6e0_0bf3,
        0xd5a7_9147,
        0x06ca_6351,
        0x1429_2967,
        0x27b7_0a85,
        0x2e1b_2138,
        0x4d2c_6dfc,
        0x5338_0d13,
        0x650a_7354,
        0x766a_0abb,
        0x81c2_c92e,
        0x9272_2c85,
        0xa2bf_e8a1,
        0xa81a_664b,
        0xc24b_8b70,
        0xc76c_51a3,
        0xd192_e819,
        0xd699_0624,
        0xf40e_3585,
        0x106a_a070,
        0x19a4_c116,
        0x1e37_6c08,
        0x2748_774c,
        0x34b0_bcb5,
        0x391c_0cb3,
        0x4ed8_aa4a,
        0x5b9c_ca4f,
        0x682e_6ff3,
        0x748f_82ee,
        0x78a5_636f,
        0x84c8_7814,
        0x8cc7_0208,
        0x90be_fffa,
        0xa450_6ceb,
        0xbef9_a3f7,
        0xc671_78f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09_e667,
        0xbb67_ae85,
        0x3c6e_f372,
        0xa54f_f53a,
        0x510e_527f,
        0x9b05_688c,
        0x1f83_d9ab,
        0x5be0_cd19,
    ];
    let mut padded = data.to_vec();
    padded.push(0x80);
    while padded.len() % 64 != 56 {
        padded.push(0);
    }
    padded.extend_from_slice(&(u64::try_from(data.len()).unwrap_or(0) * 8).to_be_bytes());
    for block in padded.chunks_exact(64) {
        let mut w = [0u32; 64];
        for (word, bytes) in w.iter_mut().zip(block.chunks_exact(4)) {
            *word = bytes.try_into().map_or(0, u32::from_be_bytes);
        }
        for i in 16..64 {
            let at = |j: usize| w.get(i - j).copied().unwrap_or(0);
            let s0 = at(15).rotate_right(7) ^ at(15).rotate_right(18) ^ (at(15) >> 3);
            let s1 = at(2).rotate_right(17) ^ at(2).rotate_right(19) ^ (at(2) >> 10);
            let next = at(16).wrapping_add(s0).wrapping_add(at(7)).wrapping_add(s1);
            if let Some(slot) = w.get_mut(i) {
                *slot = next;
            }
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh] = h;
        for (ki, wi) in K.iter().zip(w) {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ (!e & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(*ki)
                .wrapping_add(wi);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let t2 = s0.wrapping_add((a & b) ^ (a & c) ^ (b & c));
            (hh, g, f, e, d, c, b, a) = (g, f, e, d.wrapping_add(t1), c, b, a, t1.wrapping_add(t2));
        }
        for (state, add) in h.iter_mut().zip([a, b, c, d, e, f, g, hh]) {
            *state = state.wrapping_add(add);
        }
    }
    let mut digest = [0u8; 32];
    for (bytes, word) in digest.chunks_exact_mut(4).zip(h) {
        bytes.copy_from_slice(&word.to_be_bytes());
    }
    digest
}

/// Writes `bytes` as lowercase hex.
fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut text = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        for nibble in [byte >> 4, byte & 15] {
            text.push(char::from(
                DIGITS.get(usize::from(nibble)).copied().unwrap_or(b'0'),
            ));
        }
    }
    text
}

/// Builds the core from this checkout with Zig and links it.
fn from_source(target: &str, out: &Path) -> io::Result<()> {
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
    if target == "wasm32-unknown-unknown" {
        let optimize = env::var("ZEMBED_CORE_OPTIMIZE").unwrap_or_else(|_| "ReleaseSmall".into());
        zig.args([
            "-Dtarget=wasm32-freestanding",
            &format!("-Doptimize={optimize}"),
        ]);
    } else if env::var("HOST").as_deref() == Ok(target) {
        // A Debug core compiles in seconds where ReleaseSafe takes minutes, for CI's test runs.
        let optimize = env::var("ZEMBED_CORE_OPTIMIZE").unwrap_or_else(|_| "ReleaseSafe".into());
        if !["Debug", "ReleaseSafe", "ReleaseFast", "ReleaseSmall"].contains(&optimize.as_str()) {
            return Err(io::Error::other(format!(
                "ZEMBED_CORE_OPTIMIZE={optimize} is not a Zig optimize mode"
            )));
        }
        zig.args(["-Dcpu=baseline", &format!("-Doptimize={optimize}")]);
    } else {
        return Err(io::Error::other(format!(
            "a build from source supports only the host and wasm32-unknown-unknown, not {target}"
        )));
    }
    let mut stdout = io::stdout().lock();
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
        "../../tools/jsencode.zig",
        "../../tools/jsimage.zig",
    ] {
        writeln!(stdout, "cargo:rerun-if-changed={path}")?;
    }
    let status = zig.arg("--prefix").arg(out).status()?;
    if !status.success() {
        return Err(io::Error::other("zig build core failed"));
    }
    let lib_dir = out.join("lib");
    writeln!(
        stdout,
        "cargo:rustc-link-search=native={}",
        lib_dir.display()
    )?;
    writeln!(stdout, "cargo:rustc-link-lib=static=zembedcore")?;
    link_system(target, &mut stdout)
}
