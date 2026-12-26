# Python

Python runs sources on the runtime's [private files](#files) with Zembed's own interpreter.

```mermaid
flowchart LR
  source["Source"] --> scan["Import scan"]
  scan -->|"bundled modules"| cell["Cell"]
  cell --> shared["Files · tools<br/>network"]
  scan -->|"C extension"| harness["Harness<br/>py.command"]
```

Register it with `python()`. A source runs as `python -c SOURCE` runs in CPython 3.14 and returns its exit code, stdout and stderr. The library includes `math`, `collections`, `struct`, `io`, `os` and more. `open` and `os` reach the view's files, and each write reaches the volume at once.

**Example: total an order.** The source reads a CSV file, writes the total and prints it.

```ts
// Total an order on the private files.
import { Runtime } from 'zembed'
import { fs, python } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/order.csv': 'apple,3,0.5\npear,2,1.25\n' },
  tools: [fs(), python()],
})

// [!code highlight:6]
const result = await runtime.py.exec(`
rows = [line.split(',') for line in open('order.csv')]
total = sum(int(n) * float(price) for _, n, price in rows)
open('total.txt', 'w').write(f'{total:.2f}')
print(total)`)
console.log(result) // { exitCode: 0, stderr: '', stdout: '4.0\n' }
```

```zig
// Total an order on the private files.
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/order.csv",
        .data = "apple,3,0.5\npear,2,1.25\n",
    }},
    .tools = &.{ sdk.fs(.{}), sdk.python() },
});
defer runtime.deinit();

// [!code highlight:6]
var result = try runtime.py.exec(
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
let runtime = Runtime::create(
    runtime::Create::default()
        .tools(vec![runtime::fs(), runtime::python()])
        .files(vec![(
            "/work/order.csv".into(),
            b"apple,3,0.5\npear,2,1.25\n".to_vec(),
        )]),
)?;

// [!code highlight:10]
let result = runtime
    .py
    .exec(
        "rows = [line.split(',') for line in open('order.csv')]\n\
     total = sum(int(n) * float(price) for _, n, price in rows)\n\
     open('total.txt', 'w').write(f'{total:.2f}')\n\
     print(total)",
        &runtime::PythonOptions::default(),
    )
    .await?;
assert_eq!(result.stdout, "4.0\n");
```

```swift
// Total an order on the private files.
let runtime = try await Runtime.create(
  Create(tools: [fs(), python()], files: [
    ("/work/order.csv", Array("apple,3,0.5\npear,2,1.25\n".utf8))
  ]))

// [!code highlight:7]
let result = try await runtime.py.exec(
  """
  rows = [line.split(',') for line in open('order.csv')]
  total = sum(int(n) * float(price) for _, n, price in rows)
  open('total.txt', 'w').write(f'{total:.2f}')
  print(total)
  """)
precondition(result.stdout == "4.0\n")
```

The source prints `4.0` and writes `total.txt`, which `runtime.fs` and the [shell](#shell) read.

**Call tools.** The global `tools` holds the same [custom tools](#custom-tools) JavaScript calls, without `await`: `tools.market.price('tea')`. Inputs and results are Python values. A failed call raises `RuntimeError` with its message.

**Fetch.** With a [network](#network) tool, `urllib.request.urlopen` sends HTTPS GET requests to the granted hosts. Other methods raise `URLError`.

**Failures follow CPython.** An uncaught exception prints its traceback and exits with status 1. A path outside the view's grants raises `PermissionError`. A source that exhausts its fuel or memory fails with `limit`.

**C extensions go to the harness.** The interpreter cannot load numpy, pandas or matplotlib. A [manual cell](#manual) from `py.spawn()` scans imports first and yields the whole script as `py.command` when a module is missing. `py.exec()` raises `ModuleNotFoundError` instead.

**Example: answer a pandas script.** The harness replies with the table a CPython host would print.

```ts
// Answer an agent's pandas script from the harness.
import { Runtime } from 'zembed'
import { fs, python } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: {
    '/work/sales.csv': 'region,total\neast,5\nwest,7\neast,7\n',
  },
  tools: [fs(), python()],
})
using report = runtime.py.spawn(`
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
var runtime = try sdk.Runtime.create(init.gpa, init.io, .{
    .files = &.{.{
        .path = "/work/sales.csv",
        .data = "region,total\neast,5\nwest,7\neast,7\n",
    }},
    .tools = &.{ sdk.fs(.{}), sdk.python() },
});
defer runtime.deinit();
var report = try runtime.py.spawn(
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
let runtime = Runtime::create(
    runtime::Create::default()
        .tools(vec![runtime::fs(), runtime::python()])
        .files(vec![(
            "/work/sales.csv".into(),
            b"region,total\neast,5\nwest,7\neast,7\n".to_vec(),
        )]),
)?;
let mut report = runtime.py.spawn(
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
let runtime = try await Runtime.create(
  Create(tools: [fs(), python()], files: [
    ("/work/sales.csv", Array("region,total\neast,5\nwest,7\neast,7\n".utf8))
  ]))
let report = try runtime.py.spawn(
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

The reply's stdout becomes the cell's result, and no line of the script ran in Zembed.

> **Host Python**
>
> The runtime starts none. The harness can run a yielded script on a [hand](#hands) with CPython.
