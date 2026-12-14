# Python libraries

Choose packages for each call. Installing Python grants no access to host files, the network, environment variables or external programs. A private file belongs to the machine, not the host filesystem.

**Example: calculate without files.**

The compute view retains Python and drops the private file program. It caps each call at 100,000 fuel units. The dot product returns 42. A second call without `packages` reports `ModuleNotFoundError` for the same import.

```ts
// Select a vector operation for one call.
import { Os } from 'zembed/lite'
import { fs, python } from 'zembed/programs'

await using os = await Os.create({ programs: [python(), fs()] })
const compute = os.scope({ limits: { fuel: 100_000 }, programs: ['py'] })

const source = `import numpy as np
print(np.dot([2, 5], [6, 6]))`
const result = await compute.py.exec({ packages: ['numpy'], source })

console.log(result.stdout.trim())
```

The standard modules cover JSON, scalar math, mean, median and lexical POSIX paths. Optional operations cover one-dimensional numeric lists, integer sums by one string column and a single SVG line. They do not load Python wheels, fonts or time zone databases.

**Example: save one private file.**

Run this on the same owner. The compute view rejects `savefig` with `PermissionError`. Only the owner creates the sibling view with write permission. The owner reads the result.

```ts
// Select the renderer separately from the destination.
const plot = {
  packages: ['matplotlib'],
  source: `import matplotlib.pyplot as plt
plt.plot([0, 1, 2], [2, 5, 3])
plt.savefig('line.svg')`,
} as const

const writer = os.scope({ permissions: { write: ['/work/line.svg'] } })
const saved = await writer.py.exec(plot)
if (saved.code === 0) console.log((await os.fs.readText({ path: 'line.svg' })).text)
```

### Keep authority in the host

- Bind each request to its job, workspace and current view. Check the operation and resolved destination on every request. A normalized path cannot prove containment.
- Require explicit grants for host files, network destinations, environment names and external operations. These packages provide no adapters for them. Never route an import failure or denial to a local interpreter.
- Keep credentials out of input, arguments and private files. Bound supplied bytes, output and concurrent jobs. Charge shared work to the parent and reject increases in child limits.
- Keep each job's memory and pending requests separate. A [private fork](#forks) copies file grants but no live capabilities.
- Treat a lost write reply as uncertain. Never restart the source to reconstruct a pending call.

Run the same example in [Zig](https://github.com/wevm/zembed/blob/main/examples/pylib.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/pylib.rs) or [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/pylib.ts). The [operation table](https://github.com/wevm/zembed/tree/main/specs/python/010-library) lists numeric bounds and differences from the reference packages.

> **Package calls need a live owner.**
>
> [Durable Python jobs](#durable-jobs) can pause at file requests. They cannot import packages or resume a live `py.exec` call.
