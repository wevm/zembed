# Stored shell lists

Use `sh.advance` to resume a list or pipeline after process loss. The checkpoint store
keeps the shell cursor, variables, pipe bytes, remaining fuel and output. The [mount](#mounts)
keeps the authoritative journal for `/w`. Both must survive the handoff.

### Publish one step

Register `fs()` and `sh()` with an authenticated worker. Scope the shell to an explicit
list of programs. Use a unique job key for each run, even after deleting its head.
The TypeScript package loads `zembed-shell-checkpoint.wasm` on demand.

```js
// Run with the SQLite worker from bindings/ts/examples/worker.ts.
import { DatabaseSync } from 'node:sqlite'
import { Recovery } from 'zembed'
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'
import { binding, worker } from './worker.js'

using db = new DatabaseSync('workspace.sqlite')
const grants = { maxBytes: 128, read: true, write: true }
await using os = await Os.create({
  mounts: { '/w': { binding, grants, worker: worker(db) } },
  programs: [fs(), sh()],
})
const view = os.scope({ programs: ['fs', 'sh', 'cat', 'printf'] })

const store = Recovery.sqlite(db)
const source = 'printf AB >> /w/log; cat /w/log | cat'

for (let step = 0; step < 16; step++) {
  const result = await view.sh.advance({ job: 'report-1', source, store })
  if (!result) continue

  console.log(result.exitCode, new TextDecoder().decode(result.stdout))
  break
}
```

```zig
// Supply the original worker and store on each handoff.
const view = try os.scope(.{ .programs = &.{ "sh", "fs", "printf", "cat" } });

for (0..16) |_| {
    var result = try view.sh.advance(.{
        .job = "report-1",
        .store = store.store(),
        .source = "printf AB >> /w/log; cat /w/log | cat",
    }) orelse continue;
    defer result.deinit();

    std.debug.print("{d} {s}\n", .{ result.exit_code, result.stdout });
    break;
}
```

```rust
// Supply the same scoped programs and limits.
let source = "printf AB >> /w/log; cat /w/log | cat";

for _ in 0..16 {
    if let Some(result) = scope.sh.advance("report-1", source, &store)? {
        writeln!(out, "{} {}", result.exit_code, String::from_utf8_lossy(&result.stdout))?;
        break;
    }
}
```

An empty workspace prints `0 AB`. Run the same example again to read the terminal
result without another append. An undefined result means the store contains the next
checkpoint. A scheduler can stop there and resume in another process.

### Rebind after a crash

Reopen the original store and worker journal. Supply the same job, script, workspace
identity, roots, program grants and limits. A different incarnation or wider grant
fails before the SDK claims the worker. The checkpoint never carries a live epoch.

If a peer appends `C` after publication, the journal still returns the original `AB`
receipt. The next `cat` reads `ABC`. A replacement uses the revision from its own
saved lookup and conflicts after a peer update.

For `>` on a missing file, the worker must remember the missing read and support
atomic creation. If a peer creates the file first, the script stops with a conflict.

Stop on `uncertain`. After a lost store acknowledgment, reload the authoritative head.
An unresolved worker intent needs reconciliation. Never switch IDs, replay the script
with `exec`, or substitute an empty journal.

Use `exec` for private files. Stored lists accept only `/w` file paths and stream
utilities. Each captured stream and read fits 64 KiB. The host must reserve up to
4 MiB plus 36 bytes per head.

> **Keep both records.**
>
> The head identifies the next effect. Only the worker journal can distinguish an unseen request from a lost reply.
