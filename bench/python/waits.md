# Python file waits

The [runner](waits.zig) seeds `log` with `11|` before each script. All engines append `31`,
close the file and print the write count and readback. Every trial checks exit status,
stdout (`2 11|31` plus newline) and file bytes (`11|31`). Stderr passes through.

## Cold processes

The [35 samples](waits.csv) cover seven serial rounds with rotating order on Linux x86_64,
CPU 2, on 2026-12-14. Each row below reports medians. CPU sums child user and system time.
Wall time covers spawn through exit, including output collection but not validation or setup.

| Execution | CPU µs | Wall ns | Peak RSS bytes |
| --- | ---: | ---: | ---: |
| CPython 3.13.5, volatile | 11,992 | 12,116,685 | 8,916,992 |
| RustPython 0.6.1, volatile | 62,269 | 62,837,596 | 37,367,808 |
| Zembed Machine, volatile | 404 | 513,726 | 921,600 |
| Zembed checkpoint through read | 1,311 | 1,429,568 | 950,272 |
| Zembed fresh process resume | 923 | 1,002,164 | 884,736 |
| Zembed sum per checkpoint and resume pair | 2,195 | 2,400,205 | Not additive |

The candidate uses the working tree's `src/python`. The earlier `e989094` run took
2,093 µs CPU and 2,248,045 ns wall per pair. Both runs sum each round before taking the median.
All three volatile medians also rose, so these runs do not isolate the cause.

The first three rows run one process without a checkpoint. No row measures a warm interpreter.
All use OS files. Zembed uses a narrow Zig host, not its SDK volume.
RustPython uses upstream code, not Nanocode's patched 0.6.0 from [the CLI runs](README.md).

The volatile Zembed host allows 512 VM fuel units. The checkpoint policy allows 512 steps,
one per instruction or host receipt settlement. The two limits measure different work.
Neither control enforces these limits.

`stat -L` reports 641,288 bytes for the combined Zembed runner and host, 6,832,784 bytes for
CPython and 62,651,576 bytes for RustPython. These counts exclude libraries, external modules
and the separate 230,200-byte RustPython loader.

## Retained state

Only Zembed runs [continuation.zig](../../src/python/continuation.zig). The first process calls
`startFiles`, then `pending` and `advanceFiles` per instruction or settlement. It saves the
third intent before settlement, writes the read reply separately and exits with empty stdout.

Every wait retains **198 checkpoint bytes and 5 reply bytes**. The checkpoint includes source.
The parent also retains the invocation binding (32 bytes, 64 hex characters on argv).
Counts exclude filesystem metadata and block rounding. RSS measures the active process only.

The parent removes `log`. A fresh process checks the pending read ID and path, supplies the
receipt and runs to exit without the original file. A wrong binding fails with `BadStep`.
An empty-output control (`/usr/bin/true` instead of CPython) fails with `WrongOutput`.

This tests process restart, not power loss. The host trusts its own files and runs one writer.
It skips sync, atomic commit, receipt authentication and concurrent recovery.
No control attempts durable resume. The paired times exclude the gap between processes.

## Reproduce

Use Zig 0.17.1 from the Zembed root. The local loader supplies glibc 2.43 for RustPython,
which requires at least 2.42. Its startup counts toward RustPython time. Omit both loader
arguments on a compatible system.

```sh
# Build the working tree and cache the upstream Linux release outside the checkout.
set -eu
tmp=$PWD/../waits-tmp
mkdir -p "$tmp"
zig build-exe -O ReleaseSafe -fstrip --dep vm -Mroot=bench/python/waits.zig \
    -O ReleaseSafe -Mvm=src/python/root.zig -femit-bin="$tmp/waits"
cd "$tmp"
url=https://github.com/RustPython/RustPython/releases/download/2026-12-14-main-112
deb=https://deb.debian.org/debian/pool/main/g/glibc/libc6_2.43-9_amd64.deb
test -f rustpython || \
    curl -fsSL "$url/rustpython-release-Linux-x86_64-unknown-linux-gnu" -o rustpython
test -f lib.zip || curl -fsSL "$url/rustpython-lib.zip" -o lib.zip
test -f libc.deb || curl -fsSL "$deb" -o libc.deb
sha256sum -c - <<'SUMS'
f1a72ad76c06a4841ec21a939a5aab8c2b2cdd898d3b14f4f236e1a42f0daa8a  rustpython
07b5d53684e7b26cc222a5df6022bcb321fbac04a5cf167c64fe7512eff07625  lib.zip
3fc8ff537fff1ef5f01e2d4a8d1002f912c06f3e53ef959996422da554eb70b9  libc.deb
889c603f0d17cb54060951bcf4c4f9b8c9ebd9e52b392c70209bbb9755d797d9  /usr/bin/python3
SUMS
chmod +x rustpython
unzip -qo lib.zip -d pylib
dpkg-deb -x libc.deb glibc
lib=$PWD/glibc/usr/lib/x86_64-linux-gnu
stat -Lc '%n %s' waits /usr/bin/python3 rustpython "$lib/ld-linux-x86-64.so.2"
env -i PATH=/usr/bin:/bin RUSTPYTHONPATH=$PWD/pylib/Lib timeout 30 taskset -c 2 \
    "$PWD/waits" /usr/bin/python3 "$PWD/rustpython" "$lib/ld-linux-x86-64.so.2" "$lib" > samples.csv
```
