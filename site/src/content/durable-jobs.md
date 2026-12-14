# Durable jobs

A stored machine runs one finite copy, pipeline or restricted script. Each step saves its cost before work and its output before return. A replacement owner resumes the saved computation without starting the command again.

**Example: release a job after one byte.**

`Os.createStored` returns a dedicated owner. The default grant mask is zero. Grant `1` permits `cat`, and `3` permits both `pipe` and its `cat` children. Supply at most 4,096 stdin bytes when the job starts.

```ts
// Use a dedicated SQLite connection for a single tenant.
import { DatabaseSync } from 'node:sqlite'
import { Os, Recovery } from 'zembed'

const db = new DatabaseSync(':memory:')
const store = Recovery.sqlite(db)
const os = await Os.createStored({ grants: 3, store })
await os.spawn({ id: 'copy', name: 'pipe', stdin: Uint8Array.of(65, 66) })
for (let i = 0; i < 5; i++) await os.step()
const decoder = new TextDecoder()
console.log(decoder.decode((await os.getJob('copy')).stdout)) // A
await os.suspend()

const next = await Os.restoreStored({ grants: 3, store })
console.log(decoder.decode((await next.wait('copy')).stdout)) // AB
db.close()
```

The reader consumed `A` before release. Its next read returns `B`. `wait` returns the complete output, including the saved prefix. Treat a receipt as a snapshot, not another chunk to append.

### Resume a script

Grant `4` permits straight-line scalar Python with integer arithmetic, assignments and `print`. Grant `8` permits literal `echo`, single-pass `printf` or stdin `cat`, optionally piped to `cat`. Both accept at most 4,096 source bytes and no live input.

TypeScript starts with `zembed-recovery.wasm` for `cat` and `pipe`, even with all grants. Serve `zembed-recovery-programs.wasm` alongside it for scripts. The SDK loads that image only after a script admission or restore passes the grant check.

The program image checks the same request again before any store write. If the image fails to load, the store retains its prior head. A host can supply the full image through `module` to skip the base download.

Use `Os.restoreStored` in Zig and TypeScript or `Os::restore_stored` in Rust for jobs. File stores and job stores have distinct contracts. A store supplies no grants. Each owner must authorize the program independently.

**Example: hand off a calculation after one step.**

```ts
// Each owner needs its own grant.
import { Os, Recovery } from 'zembed'

const store = Recovery.memory()
const os = await Os.createStored({ grants: 4, store })
const source = new TextEncoder().encode('x = 40\nprint(x + 2)')
await os.spawnScript({ id: 'sum', name: 'python', source })
await os.step()
await os.suspend()
const next = await Os.restoreStored({ grants: 4, store })
console.log(new TextDecoder().decode((await next.wait('sum')).stdout)) // 42
```

The shell exposes stdout only at exit. A Python runtime error preserves earlier output with status `failed`. A fuel unit pays for one continuation step. Bound admissions and wall time separately.

**Example: restrict a branch from its checkpoint.**

`scope` permanently narrows a stored machine. A later call cannot restore a removed grant or raise the total fuel ceiling. `fork` copies an idle or running checkpoint into a fresh machine ID in the same store. It preserves fuel spent and may narrow the policy further.

```ts
// Run a restricted branch without spending the parent's remaining fuel.
import { Os, Recovery } from 'zembed'

const store = Recovery.memory()
const parent = await Os.createStored({ grants: 3, store })
await parent.scope({ fuel: 12, grants: 3 })
await parent.spawn({ id: 'copy', name: 'pipe', stdin: Uint8Array.of(65, 66) })
for (let i = 0; i < 5; i++) await parent.step()
const child = await parent.fork({ id: 'branch', fuel: 6, grants: 3 })
await child.suspend()
const next = await Os.restoreStored({ id: 'branch', grants: 3, store })
console.log(await next.wait('copy')) // Limited at six units with A.
console.log(await parent.wait('copy')) // Exited at twelve units with AB.
```

The host must authorize both machine IDs and cap the number of branches. Each branch has its own remaining fuel. Forks copy no filesystem, mount, network capability or external operation. A stored scope differs from a temporary view on a live machine.

### Recover after a process exits

Use a persistent SQLite file instead of `:memory:`. Reserve the connection for the adapter. Keep the same tenant and machine ID across restarts. The machine ID defaults to `default`.

After a crash, authorize replacement separately before passing `takeover: true` to `Os.restoreStored`. A lost reservation still costs one fuel unit. A lower ceiling never refunds work. If an admission reply disappears, call `getJob` with the original job ID instead of repeating `spawn`.

Discard the old owner after release, a failed publication or `ownership-lost`. Never restore a backup over a live store. A custom store must authenticate its tenant, protect checkpoint integrity and atomically compare and replace one head with a fresh token.

### Keep host capabilities separate

Installing programs grants no host authority. Stored jobs cannot open host files, read the environment, contact the network or dispatch callbacks. The store itself belongs to the host. Never pass the store or takeover policy to guest code.

`Os.restore` claims [private files](#stores) and edit receipts, not a job checkpoint. Use `Os.restoreStored` for a stored job. An existing JavaScript cell still needs its own effect journal.

The [Zig](https://github.com/wevm/zembed/blob/main/examples/recovery.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/recovery.rs) and [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/recovery.ts) examples exchange the same checkpoint. `create` writes the released head to stdout. `resume` reads it from stdin and prints `AB`.

> **Keep the original ID.**
>
> Query the stored job after a lost reply. A new [live job](#jobs) cannot resume its pipe.
