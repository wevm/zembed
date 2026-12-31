#!/bin/sh
# install.sh DIR [--tla] [--lean] [--llvm] - install the pinned tools of CI and orbs into DIR, each checked by
# sha256, and print their paths for $GITHUB_ENV: Zig, Binaryen's wasm-opt, and with a flag tla2tools.jar and
# Lean 4. --llvm adds LLVM 22 through the system's packages, which Blood compiles and links with.
# tools/toolchain.sh installs Blood itself.
set -eu
dest=$1
shift
tla= lean= llvm=
for flag; do
  case $flag in
  --tla) tla=1 ;;
  --lean) lean=1 ;;
  --llvm) llvm=1 ;;
  *) echo "install: no flag $flag" >&2; exit 1 ;;
  esac
done
mkdir -p "$dest"
case "$(uname -s)-$(uname -m)" in
  Linux-x86_64) zig_name=zig-x86_64-linux-0.17.1 zig_sha=3581863e3cbcfd0fce0efc682ce7e9e93da96668a977791d356a26d2a7e9b17a
    binaryen_name=binaryen-version_133-x86_64-linux binaryen_sha=2dc9c7813f5375db93d96ead4b78222fcc3e2677bbb832297af4797782a37489
    lean_name=lean-4.36.0-linux lean_sha=2b7ab1ed8b92d2e6abfaf41344823b510064dbc9c0260cac73eb496ab2dea6eb ;;
  Linux-aarch64) zig_name=zig-aarch64-linux-0.17.1 zig_sha=a1546d5646eb184437918d6635ca6b762a0e889eac09cef720ee7a1ed3fe7795
    binaryen_name=binaryen-version_133-aarch64-linux binaryen_sha=89c07ea56faf38d0fbecf36ca8ec0721756716185f265b568e133d427f299bf8
    lean_name=lean-4.36.0-linux_aarch64 lean_sha=35471998152191ef809418ce5bf61f8fc5f209e5e3be05b48bdc4949fdb3e726 ;;
  Darwin-arm64) zig_name=zig-aarch64-macos-0.17.1 zig_sha=75f1bc7a1e9852f17ec9a0c1895f767c4ec56d46bc8a834920eece1d0359dd8d
    binaryen_name=binaryen-version_133-arm64-macos binaryen_sha=ad66da82ac13f163e424b1643f16c6dfcccc98b5966296b43e52d3cab04f84a8
    lean_name= lean_sha= ;;
  *) echo "no pinned Zig for $(uname -s)-$(uname -m)" >&2; exit 1 ;;
esac
sum() { if command -v sha256sum >/dev/null; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }
# A slow origin can consume the whole job before the compiler starts. Check every mirror's bytes.
fetch_zig() {
  for base in https://zig.squirl.dev https://pkg.hexops.org/zig https://ziglang.org/download/0.17.1; do
    echo "Fetch Zig from $base" >&2
    if curl -fsSL --connect-timeout 5 --max-time 30 -o "$dest/zig.tar.xz" "$base/$zig_name.tar.xz" &&
      [ "$(sum "$dest/zig.tar.xz")" = "$zig_sha" ]; then
      return 0
    fi
  done
  echo "No download matched the pinned Zig sha256" >&2
  return 1
}
fetch_zig
tar -xJf "$dest/zig.tar.xz" -C "$dest"
curl -fsSL --retry 6 --retry-all-errors -o "$dest/binaryen.tar.gz" "https://github.com/WebAssembly/binaryen/releases/download/version_133/$binaryen_name.tar.gz"
[ "$(sum "$dest/binaryen.tar.gz")" = "$binaryen_sha" ] || { echo "binaryen sha256 mismatch" >&2; exit 1; }
tar -xzf "$dest/binaryen.tar.gz" -C "$dest"
rm -f "$dest/zig.tar.xz" "$dest/binaryen.tar.gz"
echo "ZIG=$dest/$zig_name/zig"
echo "WASM_OPT=$dest/binaryen-version_133/bin/wasm-opt"
if [ -n "$tla" ]; then
  # tla2tools v1.8.0 is a pre-release that upstream republishes in place. This is the jar of
  # 2026-11-26, which the release tla2tools-1.8.0-67f9575c of this repository keeps as asset
  # 868378119. With GH_TOKEN or GITHUB_TOKEN it comes through the API, which a private repository needs.
  tla_sha=67f9575c3b9ef7a0787b1bded34812862ffe79d711298e5a75b1a77720b19928
  tla_token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
  # Dozens of parallel release jobs can trip the API's secondary rate limit with one token. The
  # public download serves the same jar, and the sha256 check below covers both. github.com
  # downloads refuse such bursts with 403 too, so they back off for about a minute.
  if [ -n "$tla_token" ] &&
    curl -fsSL --retry 3 --retry-all-errors -H "Authorization: Bearer $tla_token" -H "Accept: application/octet-stream" -o "$dest/tla2tools.jar" https://api.github.com/repos/wevm/zembed/releases/assets/868378119; then
    :
  else
    curl -fsSL --retry 6 --retry-all-errors -o "$dest/tla2tools.jar" https://github.com/wevm/zembed/releases/download/tla2tools-1.8.0-67f9575c/tla2tools.jar
  fi
  [ "$(sum "$dest/tla2tools.jar")" = "$tla_sha" ] || { echo "tla2tools sha256 mismatch" >&2; exit 1; }
  echo "TLA2TOOLS_JAR=$dest/tla2tools.jar"
fi
if [ -n "$lean" ]; then
  [ -n "$lean_name" ] || { echo "no pinned Lean for $(uname -s)-$(uname -m)" >&2; exit 1; }
  curl -fsSL --retry 3 --retry-all-errors -o "$dest/lean.tar.zst" "https://github.com/leanprover/lean4/releases/download/v4.36.0/$lean_name.tar.zst"
  [ "$(sum "$dest/lean.tar.zst")" = "$lean_sha" ] || { echo "lean sha256 mismatch" >&2; exit 1; }
  tar --zstd -xf "$dest/lean.tar.zst" -C "$dest"
  rm -f "$dest/lean.tar.zst"
  echo "LEAN=$dest/$lean_name/bin/lean"
fi
if [ -n "$llvm" ]; then
  if [ "$(uname -s)" = Darwin ]; then
    brew install --quiet llvm@22 lld@22 >&2
    bin=$(brew --prefix llvm@22)/bin
    echo "BLOOD_CC=$bin/clang"
    echo "BLOOD_WASM_LD=$(brew --prefix lld@22)/bin/wasm-ld"
    echo "ZEMBED_CLANG=$bin/clang"
    echo "ZEMBED_LD=$(brew --prefix lld@22)/bin/ld.lld"
    for tool in ar nm objcopy; do echo "ZEMBED_$(echo $tool | tr a-z A-Z)=$bin/llvm-$tool"; done
  else
    if [ ! -x /usr/bin/clang-22 ]; then
      codename=$(. /etc/os-release && echo "$VERSION_CODENAME")
      curl -fsSL --retry 6 --retry-all-errors https://apt.llvm.org/llvm-snapshot.gpg.key |
        sudo tee /etc/apt/trusted.gpg.d/llvm.asc >/dev/null
      echo "deb https://apt.llvm.org/$codename/ llvm-toolchain-$codename-22 main" |
        sudo tee /etc/apt/sources.list.d/llvm.list >/dev/null
      # A runner's other third-party lists can fail the update.
      [ -z "${CI:-}" ] || sudo find /etc/apt/sources.list.d -type f ! -name ubuntu.sources ! -name llvm.list -delete
      sudo apt-get update -q >&2
      sudo apt-get install -y -q --no-install-recommends clang-22 lld-22 llvm-22 musl-dev >&2
    fi
    echo "BLOOD_CC=/usr/bin/clang-22"
    echo "BLOOD_WASM_LD=/usr/lib/llvm-22/bin/wasm-ld"
  fi
fi
