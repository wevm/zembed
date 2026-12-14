# PY-010. Python libraries

**A library call consumes the job's fuel and arena without acquiring host authority.**

## Motivation

A short expression can sort many rows or expand one shared list into a large string.
Metering only VM instructions misses that work. A library that opens a file directly also
bypasses the job's view and request receipts.

## Design

```text
source -> VM import policy -> compiled operation -> value or error
              |                       |
         package names           job fuel + arena

savefig -> SVG bytes -> VM write request -> scoped file policy -> reply
```

The VM checks package selection before binding optional names. `has` reports compiled
support only. The VM supplies `alloc` and `charge` to `call`. Results borrow the input
or the current arena until the machine resets. No library keeps process state.

### Standard modules

| Module | Operations | Boundary |
| --- | --- | --- |
| `json` | `loads`, `dumps` | One argument, string keys, default separators and ASCII escaping. Up to 128 containers per path and signed 64-bit integers. |
| `math` | `acos`, `asin`, `atan`, `atan2`, `ceil`, `cos`, `degrees`, `exp`, `fabs`, `factorial`, `floor`, `gcd`, `isfinite`, `log`, `log10`, `log2`, `radians`, `sin`, `sqrt`, `tan`, `trunc` | Arithmetic requires finite inputs. Factorial stops at 20. Transcendentals can differ in the last bits. |
| `statistics` | `mean`, `median` | Numeric lists and ranges. Empty inputs raise `ValueError`. Mean keeps at most 128 extended precision partials. |
| `posixpath`, `os.path` | `basename`, `dirname`, `isabs`, `join`, `normpath` | String operations only. Import `posixpath` directly. These functions cannot check containment or follow links. |

JSON borrows unescaped strings from the job and emits printable ASCII runs together.
It converts lone surrogate escapes to internal WTF-8 and escapes them on output.

Repeated keys retain their original position and the last value. Each comparison consumes
fuel, including equal-length key bytes. A wide object can cost quadratic work.

### Optional operations

| Selection | Operations | Boundary |
| --- | --- | --- |
| `numpy` | `array`, `add`, `multiply`, `sum`, `dot` | Scalars and one-dimensional numeric lists. Scalars and singleton vectors broadcast for elementwise operations. Vector dot requires equal lengths. |
| `pandas` | `DataFrame(data).groupby(key).sum().to_dict()` | Equal-length columns. Sort by one string key. Sum each integer column and preserve column order. |
| `matplotlib` | `matplotlib.pyplot.plot(x, y)` and `savefig(path)` | One finite line with matching nonempty lists. Save SVG only. The last plot replaces the previous one. |

Arrays use lists without dtype metadata. Integer operations wrap at 64 bits.
The integer dot loop checks both vectors before it sums products. Floating reductions run left to right.

At 16 rows or more, the group sum counts up to eight distinct labels in sorted bins.
Smaller tables and a ninth label select heap sort. Both paths consume the same fuel for the same shape and maximum label width.

The [versioned style](../../../src/python/lib/line_v1.zon) fixes the figure at 460.8 by
345.6 points. Near-constant axes project to their midpoint. The frame reserves 512 bytes
plus 24 per point. The VM owns the figure and the write request. The renderer never accepts a path.

The renderer writes six decimal places. Near a rounding tie it rounds the shortest decimal representation.
No fonts, labels, ticks, time zones or package loaders ship here.

## Laws and invariants

- **Authority.** Selection never grants files, network, environment variables, tools or processes. Check each write against the current view, even after an earlier success.
- **Accounting.** Charge before the corresponding scan, allocation or expansion. A failed charge stops the call. The VM owns the remaining allowance.
- **Isolation.** Each job starts with fresh globals and no figure. A child cannot copy an owner's broader grants. Never use lexical normalization as permission.
- **Recovery.** A native primitive finishes or fails within one VM instruction. It cannot checkpoint midway. Refuse durable admission without portable state. Never replay source after an uncertain effect.

## Alternatives

Host packages could expose machine files or load arbitrary extensions. Versioned Zig code
keeps the same operations on both targets. This choice limits package coverage. Keep the
previous runtime for unsupported work and pending jobs.

## Verification

[Lean](lean/Library.lean) proves exact spending for finite lists of natural costs and
monotonicity under a narrower initial budget. It proves the reservation bound assuming a
512-byte frame and ten-byte coordinates. It also proves that row permutations preserve
each key's total modulo 2⁶⁴. These are model properties, not a compiler proof.

[Simulation](dst/run.zig) compares fuel across slices on six programs and 600 seeds.
It reuses storage after a granted call and checks omitted packages, refused writes,
uncertain writes and exhausted fuel. The old projection fails seed 2.

[Differential checks](dst/compare.py) compare 400 programs per target with CPython.
Inputs include late float promotion, escaped text and the row and label thresholds.
Plot checks compare the view box, commands and line coordinates, not labels or metadata.

The crash check kills each process at a write. A fresh process rejects its stale reply.
This tests refusal, not durable recovery or all nine SDK transfers.

```sh
# Run in a checkout with the VM and library together. Install the benchmark requirements first.
dst=specs/python/010-library/dst
lean specs/python/010-library/lean/Library.lean
zig build python wasm-python
python -I "$dst/compare.py" zig-out/bin/zembed-python zig-out/bin/zembed-python.wasm
zig build --build-file "$dst/json_fuzz.zig" --cache-dir "$PWD/.zig-cache" -j1 --fuzz=10000
zig run --dep python_vm -Mroot="$dst/run.zig" -Mpython_vm=src/python/root.zig
zig build-exe -target wasm32-freestanding -fno-entry -rdynamic -OReleaseSmall \
  --dep python_vm -Mroot="$dst/run.zig" -target wasm32-freestanding -OReleaseSmall \
  -Mpython_vm=src/python/root.zig -femit-bin=zig-out/sim.wasm
wasm-opt --all-features -Oz zig-out/sim.wasm -o zig-out/checked.wasm
node -e 'const m=new WebAssembly.Module(require("fs").readFileSync("zig-out/checked.wasm"))
  const e=new WebAssembly.Instance(m).exports
  for(let seed=0; seed<600; seed++) if(e.check(seed)) throw Error(`seed ${seed}`)'
```

## References

[Interpreter](../000-overview/README.md) · [Implementation](../../../src/python/lib/root.zig) · [Matched programs](../../../bench/pylib/README.md)

### Prior art

- [CPython 3.13.5 JSON](https://github.com/python/cpython/tree/v3.13.5/Lib/json) sets key order and default formatting.
- [POSIX paths](https://github.com/python/cpython/blob/v3.13.5/Lib/posixpath.py) define leading slash and parent handling.
- [NumPy dot](https://numpy.org/doc/stable/reference/generated/numpy.dot.html) defines scalar and vector products.
- [Group sums](https://pandas.pydata.org/docs/reference/api/pandas.core.groupby.DataFrameGroupBy.sum.html) define per-column aggregation.
- [Matplotlib transforms](https://github.com/matplotlib/matplotlib/blob/v3.11.2/lib/matplotlib/transforms.py) distinguish nearly constant axes from ordinary ranges.
