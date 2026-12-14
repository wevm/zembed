#!/bin/sh
set -eu

# Run from the pinned nanocode checkout. Keep its manifests and lockfile intact.
test "$(git rev-parse HEAD)" = 3bd6e6f9e1b4343e962145e738f57ea18c12ac04
out=target/zembed-os
mkdir -p "$out"
cp "$(dirname "$0")/programs.rs" "$out/"
cargo build --locked --release -j2 -p nanocode-python -p nanocode-workspace \
    -p nanocode-workspace-fs --message-format=json-render-diagnostics > "$out/build.jsonl"

# Link the standalone driver to Cargo's exact release artifacts, even in a reused target tree.
# Cargo also builds nanocode-sys unoptimized for build scripts.
jq -ser '
    [.[] | select(.reason == "compiler-artifact" and .profile.opt_level != "0")
     | {name: .target.name, path: (.filenames[] | select(endswith(".rlib")))}] as $libs
    | ([.[] | .filenames[]? | sub("/[^/]+$"; "")] | unique[] | "-Ldependency=" + .),
      ("djs_embed", "nanocode_python", "nanocode_shell", "nanocode_sync", "nanocode_sys",
       "nanocode_workspace", "nanocode_workspace_fs" | . as $name
       | [$libs[] | select(.name == $name) | .path] | unique
       | if length == 1 then "--extern=" + $name + "=" + .[0]
         else error("expected one rlib for " + $name) end)
' "$out/build.jsonl" > "$out/args"
rustc --edition=2024 -C opt-level=3 -C lto=off -C codegen-units=16 -C strip=symbols \
    "@$out/args" "$out/programs.rs" -o "$out/programs"
