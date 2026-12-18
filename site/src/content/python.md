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

**On a store.** With a [store](#persistence), a source's edits commit as a shell script's do, before its result or wait reaches the host.

**Escalate C extensions to the harness.** numpy, pandas and matplotlib are C extensions, which Zembed's interpreter cannot load. A [manual cell](#manual) from `py.spawn()` scans the source's imports before any guest code runs.

An import names a missing module when neither the bundled library nor `sys.path` on the volume holds it. An import inside a `try` that catches `ImportError` stays local, as does a relative or dynamic import. Any other missing module yields the whole script as `py.command`.

The request holds `source`, `argv`, `stdin`, `cwd` and `modules`, the missing top-level names. The harness runs the script elsewhere, such as on a host CPython, and resolves with `{ status, stdout?, stderr? }`, which becomes the result. A rejection runs the script in the cell, which raises `ModuleNotFoundError`.

`py.exec()`, `tools.py.exec` and `python -c` from the shell never yield and raise `ModuleNotFoundError`. The pandas and matplotlib packages stay host-only. A pure numpy subset may run in the cell later.

**Example: answer a pandas script.** The agent's script groups sales with pandas, so the cell yields it before it runs. The harness replies with the table a CPython host would print.

```ts
// Answer an agent's pandas script from the harness.
import { Sandbox } from 'zembed'
import { fs, python } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: {
    '/work/sales.csv': 'region,total\neast,5\nwest,7\neast,7\n',
  },
  tools: [fs(), python()],
})
using report = sandbox.py.spawn(`
import pandas as pd
sales = pd.read_csv('sales.csv')
print(sales.groupby('region')['total'].sum())`)

// [!code highlight:10]
const call = (await report.next())!.pending[0]!
if (call.type === 'tool') console.log(call.name) // py.command
report.resolve({
  id: call.id,
  value: {
    status: 0,
    stdout:
      'region\neast    12\nwest     7\nName: total, dtype: int64\n',
  },
})
await report.next()

if (report.result?.status === 'ok')
  console.log(report.result.value?.stdout)
// region
// east    12
// west     7
// Name: total, dtype: int64
```

```zig
// Answer an agent's pandas script from the harness.
var sandbox = try sdk.Sandbox.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/sales.csv",
        .data = "region,total\neast,5\nwest,7\neast,7\n",
    }},
    .tools = &.{ sdk.fs(.{}), sdk.python() },
});
defer sandbox.deinit();
var report = try sandbox.py.spawn(
    \\import pandas as pd
    \\sales = pd.read_csv('sales.csv')
    \\print(sales.groupby('region')['total'].sum())
, .{});
defer report.deinit();

// [!code highlight:5]
const call = (try report.next()).?.pending[0];
try std.testing.expectEqualStrings("py.command", call.tool);
try report.resolve(.{ .id = call.id, .value =
    \\{"status":0,"stdout":"region\neast    12\nwest     7\nName: total, dtype: int64\n"}
});
_ = try report.next();

var result = try report.result(null);
defer result.deinit();
try std.testing.expectEqualStrings(
    \\{"exitCode":0,"stderr":"","stdout":"region\neast    12\nwest     7\nName: total, dtype: int64\n"}
, result.value.?);
```

```rust
// Answer an agent's pandas script from the harness.
let sandbox = Sandbox::create(
    sandbox::Create::default()
        .tools(vec![sandbox::fs(), sandbox::python()])
        .files(vec![(
            "/work/sales.csv".into(),
            b"region,total\neast,5\nwest,7\neast,7\n".to_vec(),
        )]),
)?;
let mut report = sandbox.py.spawn(
    "import pandas as pd\n\
     sales = pd.read_csv('sales.csv')\n\
     print(sales.groupby('region')['total'].sum())",
)?;

// [!code highlight:14]
let wait = report.next().await?.ok_or("missing wait")?;
let Some(Call::Tool { id, tool, .. }) =
    wait.pending.first().cloned()
else {
    return Err("missing call".into());
};
assert_eq!(tool, "py.command");
report.resolve(
    id,
    json!({
        "status": 0,
        "stdout": "region\neast    12\nwest     7\nName: total, dtype: int64\n",
    }),
)?;
report.next().await?;

let result = report.result().ok_or("missing report")??;
let value = result.value.ok_or("missing value")?;
let stdout = value.get("stdout").and_then(Value::as_str);
assert_eq!(
    stdout,
    Some(
        "region\neast    12\nwest     7\nName: total, dtype: int64\n"
    )
);
```

```swift
// Answer an agent's pandas script from the harness.
let sandbox = try await Sandbox.create(
  Create(tools: [fs(), python()], files: [
    ("/work/sales.csv", Array("region,total\neast,5\nwest,7\neast,7\n".utf8))
  ]))
let report = try sandbox.py.spawn(
  """
  import pandas as pd
  sales = pd.read_csv('sales.csv')
  print(sales.groupby('region')['total'].sum())
  """)

// [!code highlight:6]
let wait = try await report.next()
guard case .tool(let id, "py.command", _, _, _)? = wait?.pending.first
else { fatalError("expected py.command") }
_ = try report.resolve(id, [
  "status": 0,
  "stdout": "region\neast    12\nwest     7\nName: total, dtype: int64\n"])
_ = try await report.next()

let result = try report.result()!.get()
let stdout = result.value?["stdout"]?.string
precondition(stdout == "region\neast    12\nwest     7\nName: total, dtype: int64\n")
```

The reply's stdout becomes the cell's result, and no line of the script ran in the sandbox.

> **No host Python**
>
> The interpreter is part of the sandbox core, so a source never starts a process on the host. A missing module reaches the harness only as `py.command`, and only the harness decides where the script runs.
