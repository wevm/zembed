# Python conformance corpus

These cases measure Zembed's Python against CPython 3.15. Each case runs in a fresh machine through `tools/pyspec.zig`, with its suite directory as the files under `/work/<suite>`. The runner compares the exit status and stdout with the case's CPython golden. The last line of stderr, the exception CPython printed, counts as a separate score.

```sh
# Run every case and check the outcome against expected-failures.txt.
zig build test:python:conformance -Dpython-jobs=4
# Rewrite expected-failures.txt and score.md after an intended change.
zig build test:python:conformance -Dpython-update -Dpython-jobs=4
# Run the cases whose id starts with a prefix, or show one case in full.
zig build test:python:conformance -Dpython-only=basics/dict
zig build python-case -Dpython-case=basics/dict1.py
```

## Provenance

`micropython/` holds the test scripts of [MicroPython](https://github.com/micropython/micropython) at commit `483a622c44df09ef52c32381fddf0a32d605b9fd`, copied unmodified, under the MIT license in `micropython/LICENSE`. It takes the `basics`, `float`, `unicode`, `misc`, `stress`, `import`, `io` and `extmod` suites with their data files and packages. MicroPython's `.exp` files stay out. A script that printed `SKIP` under CPython stayed out too, since it tests a MicroPython-only feature.

The goldens are the oracle, not MicroPython's expectations. `goldens/<suite>.golden` records what CPython 3.15.0rc2 (the `uv` build for x86_64 Linux) printed for each script, since the engine follows 3.15. `tools/pygolden.py` records them: run `python3 tools/pygolden.py PATH_TO_PYTHON3.15` from the root. It runs each script three times in a fresh copy of its directory, with `PYTHONHASHSEED=0`, `-B`, `LC_ALL=C.UTF-8`, an empty stdin and a 2 GiB address-space limit. A record whose runs differ carries `flaky=1`.

A record is a header line, `@@ <id> status=<n> out=<bytes> err=<bytes> flaky=<0|1>`, then the stdout bytes, the last line of stderr and a newline.

## Groups

`groups.txt` names the cases left out of the denominator, each with its reason. 19 need host sockets, which a sandbox never opens. 3 have CPython output that is not reproducible, and CPython crashes on 1. 1 prints CPython's own bytecode offsets, which no other implementation's code objects share. Every other case counts toward "matches CPython 3.15: N/M", including cases that need modules Zembed does not have yet.

## Files

- **`expected-failures.txt`.** Every failing counted case with what differed. A run fails on a case outside the list that fails, or a listed case that passes.
- **`score.md`.** The recorded score by suite.
- **`fuzz.zig` and `fuzz/`.** The fuzz targets of the compiler and the machine, with their corpora. `fuzz/compile.txt` holds 80 small MicroPython scripts from `micropython/` and `fuzz/run.txt` 50 passing `basics` scripts, copied whole under the same license. `zig build test-corpora` runs both, and `zig build fuzz-python -Dpython-fuzz=compile --fuzz=N` searches one.
