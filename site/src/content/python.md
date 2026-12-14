# Embedded Python

Register Python on a machine to run short scripts without a host interpreter or shell.
Each invocation starts with fresh globals and streams. Only the private workspace persists across calls.

**Example: read a private price.**

```ts
// Grant the script read access to one private file.
import { Os } from 'zembed/lite'
import { fs, python } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price': '21' },
  programs: [fs(), python()],
})
const view = os.scope({ permissions: { read: ['/work/price'] } })

const result = await view.py.exec({ source: "print(2 * int(open('price').read()))" })
if (result.code !== 0) throw new Error(result.stderr)

console.log(result.stdout.trim())
```

The script prints `42`. Remove `fs()` to deny file requests. Keep the owner alive until the call returns.

| Host | Register | Run source | Run an argument vector |
| --- | --- | --- | --- |
| TypeScript | `python()` | `os.py.exec` | `os.py.command` |
| Zig | `sdk.python()` | `os.py().exec` | `os.py().command` |
| Rust | `os::python()` | `os.py().exec` | `os.py().command` |

### Use cases

Use `exec` for inline calculations. Use `command` for `python` or `python3` with `-c`, `-m`, a private script path or stdin.
Supply finite text input. Inspect the exit code and both streams before accepting the result.

Register `sh()` and `python()` together for [shell lists](#shell). Keep `sh` and `py`
in the scope to run either name as a standalone command without pipes or redirection.

The language subset supports functions, loops, exceptions and text files. Integers fit signed 64 bits.
List and dictionary comprehensions accept single names as targets and strings as dictionary keys.
Classes, generators and native extensions fall outside the subset. Select optional embedded packages per call.

```python
# Skip blank input lines and sum the remaining values.
import sys

print(sum([int(line) for line in sys.stdin if line.strip()]))
```

### Next steps

Reserve at least 5 MiB per SDK invocation. Limit each source module and each output stream to 64 KiB.
Process loss ends `py.exec` and `py.command`. Inspect earlier writes before starting another call.

For straight-line scripts that must survive process loss, start a [durable job](#durable-jobs) with `spawnPythonFiles`.
The host approves each file request separately. A new owner cannot repeat an accepted write.

Run the [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/python.ts),
[Zig](https://github.com/wevm/zembed/blob/main/examples/python.zig) or
[Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/python.rs) example.

> **Choose packages per call.**
>
> [Python libraries](#python-libraries) add operations, not access to [private files](#files) or host resources.
