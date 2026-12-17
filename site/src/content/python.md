# Python

Python runs sources on the sandbox's [private files](#files) with Zembed's own interpreter. No source ever reaches a host Python or a host program.

Register it with `python()` from `zembed/tools`. Zig passes `sdk.python()`, Rust passes `sandbox::python()`, and Swift passes `python()`. The tool installs the namespace `py` and adds `py` to `capabilities.languages`. JavaScript guests run Python through `tools.py.exec`.

**Wait for a tool.** `sandbox.py.spawn(source, { stdin, argv })` starts a [manual cell](#manual). In this mode, `tools.freight("Lisbon")` requests a text reply. A rejection raises `RuntimeError`. The loop runs registered actions such as `tools.freight.quote("Lisbon")` before it yields.

`sandbox.py.restore({ checkpoint })` resumes a Python wait. For Python inside shell or JavaScript, restore the outer cell instead. The result carries `exitCode`, `stdout` and `stderr` in `value`.

**Example: total an order.** The source reads a CSV file, writes the total to a new file and prints it.

```ts
// Total an order on the private files.
import { Sandbox } from 'zembed'
import { fs, python } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/order.csv': 'apple,3,0.5\npear,2,1.25\n' },
  tools: [fs(), python()],
})

// [!code highlight:6]
const result = await sandbox.py.exec(`
rows = [line.split(',') for line in open('order.csv')]
total = sum(int(n) * float(price) for _, n, price in rows)
open('total.txt', 'w').write(f'{total:.2f}')
print(total)`)
console.log(result) // { exitCode: 0, stderr: '', stdout: '4.0\n' }
```

```zig
// Total an order on the private files.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/order.csv",
        .data = "apple,3,0.5\npear,2,1.25\n",
    }},
    .tools = &.{ sdk.fs(.{}), sdk.python() },
});
defer sandbox.deinit();

// [!code highlight:6]
var result = try sandbox.py.exec(
    \\rows = [line.split(',') for line in open('order.csv')]
    \\total = sum(int(n) * float(price) for _, n, price in rows)
    \\open('total.txt', 'w').write(f'{total:.2f}')
    \\print(total)
, .{});
defer result.deinit();
std.debug.print("{s}", .{result.stdout}); // 4.0
```

```rust
// Total an order on the private files.
let sandbox = Sandbox::create(
    sandbox::Create::default()
        .tools(vec![sandbox::fs(), sandbox::python()])
        .files(vec![(
            "/work/order.csv".into(),
            b"apple,3,0.5\npear,2,1.25\n".to_vec(),
        )]),
)?;

// [!code highlight:10]
let result = sandbox
    .py
    .exec(
        "rows = [line.split(',') for line in open('order.csv')]\n\
     total = sum(int(n) * float(price) for _, n, price in rows)\n\
     open('total.txt', 'w').write(f'{total:.2f}')\n\
     print(total)",
        &sandbox::PythonOptions::default(),
    )
    .await?;
assert_eq!(result.stdout, "4.0\n");
```

```swift
// Total an order on the private files.
let sandbox = try await Sandbox.create(
  Create(tools: [fs(), python()], files: [
    ("/work/order.csv", Array("apple,3,0.5\npear,2,1.25\n".utf8))
  ]))

// [!code highlight:7]
let result = try await sandbox.py.exec(
  """
  rows = [line.split(',') for line in open('order.csv')]
  total = sum(int(n) * float(price) for _, n, price in rows)
  open('total.txt', 'w').write(f'{total:.2f}')
  print(total)
  """)
precondition(result.stdout == "4.0\n")
```

The source writes `total.txt` on the private volume, so `sandbox.fs`, the [shell](#shell) and later runs read it.

**What a source can do.** A source runs as `python -c SOURCE` runs in CPython 3.14 and returns its exit code, stdout and stderr. `stdin` sets the text `sys.stdin` and `input()` read, and `argv` follows `-c` in `sys.argv`.

The interpreter covers the language through `match`, generators, `async` and f-strings. Its library includes `math`, `collections`, `heapq`, `struct`, `array`, `string`, `io`, `os` and `os.path`. The [conformance score](https://github.com/wevm/zembed/blob/main/tests/python/score.md) counts the MicroPython test cases whose output matches CPython 3.14.

**Files.** `open` and `os` reach the view's files. A relative path starts at the view's working directory, and each write reaches the volume at once, so a file that is never closed keeps its data.

**Failures follow CPython.** An uncaught exception prints its traceback to stderr and ends with status 1, and `sys.exit(n)` ends with status `n`. A path outside the view's grants raises `PermissionError`, which a source can catch.

**Grants and limits.** A source uses the grants of the view that runs it. `fs` in the view's [tools](#scopes) grants it the view's file roots, and without `fs` a source computes but names no file. A view without `py` refuses every source with `denied`.

Each source charges the view's fuel and holds at most the view's memory. A source that exhausts either fails with `limit`, and closing the sandbox ends a run between slices with `closed`.

Python needs a sandbox without a [store](#persistence). Creating one with both fails with `unsupported`.

> **No host Python**
>
> The interpreter is part of the sandbox core, so a source never starts a process on the host and imports only the bundled library and the view's files.
