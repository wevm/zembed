# Durable jobs

A stored machine holds one copy, pipeline, restricted script or manual JavaScript checkpoint. Each step saves its cost before work and its output before return. A replacement owner resumes the saved computation without starting the command again.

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

### Approve a Python file request

Grant `20` combines Python (`4`) and the effect journal (`16`). The `read` and `write` flags limit guest requests. Neither flag authorizes host access. File jobs use the programs image and cannot fork.

The host assigns a nonzero 32-byte binding to one invocation. Keep its association with the tenant, workspace, source and revision in trusted storage across restarts. Never trust a binding from the checkpoint alone.

```ts
// This host keeps one invocation and its only permitted file in memory.
import { Os, Recovery } from 'zembed'

const owner = await Os.createStored({ grants: 20, store: Recovery.memory() })
const binding = crypto.getRandomValues(new Uint8Array(32))
const id = 'copy'
const source = "print(open('log').read())"

await owner.spawnPythonFiles({ binding, id, read: true, source, write: false })
while ((await owner.getJob(id)).status === 'running') {
  const file = await owner.getPythonFile(id)
  if (!file) {
    await owner.step()
    continue
  }

  const { call, data, kind, path, phase } = file
  if (
    phase !== 'intent' ||
    !binding.every((byte, i) => byte === file.binding[i]) ||
    kind !== 'read' ||
    path !== 'log' ||
    data.length !== 0
  ) {
    throw new Error('Denied')
  }

  await owner.acceptPythonFile({ binding, call, data, id, kind, path })
  const reply = new TextEncoder().encode('AB')
  await owner.recordPythonFile({ binding, call, data: reply, id, status: 'ok' })
}

console.log(new TextDecoder().decode((await owner.getJob(id)).stdout)) // AB
```

`getPythonFile` returns `null` between requests. At a pending request, `step` and `wait` reject with `busy`. Check `getJob` for terminal status. Only a fresh `acceptPythonFile` success permits one dispatch. Never dispatch from an `accepted` checkpoint.

After a crash, approve an `intent` again before acceptance. Takeover after acceptance but before recording fails the job without replay. Reconcile the destination separately. After recording, the next owner continues from the saved result.

Source and paths use UTF-8 text. Only a successful read returns data, at most 4,096 UTF-8 bytes. Pass empty bytes for successful writes and appends, and for `missing`, `denied` or `uncertain` results.

Opening in `w` mode requests an empty write. Opening in `a` mode requests an empty append. Each subsequent `write` requests a separate append. Check the exact path and bytes on every call.

### Restrict a branch from its checkpoint

`scope` permanently narrows a stored machine. A later call cannot restore a removed grant or raise the total fuel ceiling. `fork` copies an idle or running checkpoint into a fresh machine ID in the same store. It preserves fuel spent and may narrow the policy further.

```ts
// Run a restricted branch without spending the parent's remaining fuel.
import { Os, Recovery } from 'zembed'

const store = Recovery.memory()
const parent = await Os.createStored({ grants: 3, store })
await parent.scope({ fuel: 12, grants: 3 })

await parent.spawn({ id: 'copy', name: 'pipe', stdin: Uint8Array.of(65, 66) })
for (let i = 0; i < 5; i++) await parent.step()

const child = await parent.fork({ fuel: 6, grants: 3, id: 'branch' })
await child.suspend()

const next = await Os.restoreStored({ grants: 3, id: 'branch', store })
console.log(await next.wait('copy')) // Limited at six units with A.
console.log(await parent.wait('copy')) // Exited at twelve units with AB.
```

The host must authorize both machine IDs and cap the number of branches. Each branch has its own remaining fuel. Forks copy no filesystem, mount, network capability or external operation. A stored scope differs from a temporary view on a live machine.

### Recover one JavaScript tool call

Grant `16` permits a manual cell checkpoint. It grants no tool. TypeScript loads `zembed-recovery-cell.wasm` on demand. The JavaScript VM uses its own image and execution limits.

The trusted host checks the sole pending call and approves its exact destination and arguments. This example permits only an append of `B` to a local string. Use a persistent store across processes.

```ts
// Keep the approved request private until acceptance commits.
import { Os, Recovery } from 'zembed'
import { javascript } from 'zembed/programs'

const store = Recovery.memory()
const owner = await Os.createStored({ grants: 16, store })
await using vm = await Os.create({ programs: [javascript()] })

const cell = vm.js.spawn({ source: `text(await tools.append('B'))` })
const [call] = cell.state.pending
if (
  cell.state.pending.length !== 1 ||
  call?.type !== 'tool' ||
  call.name !== 'append' ||
  call.input !== 'B'
) {
  throw new Error('Denied')
}

const encode = new TextEncoder()
const request = {
  arguments: encode.encode(JSON.stringify(call.input)),
  call: call.id,
  id: 'copy',
  snapshot: cell.snapshot(),
  tool: call.name,
}
cell.close()
await owner.checkpointCell(request)

let log = 'A'
await owner.acceptEffect(request)
log += call.input
await owner.recordEffect({ call: call.id, id: 'copy', reply: encode.encode(log) })

// After the original owner stops, authorize takeover separately.
const next = await Os.restoreStored({ grants: 16, store, takeover: true })
const saved = await next.getCell('copy')
if (saved.phase === 'recorded') {
  const resumed = vm.js.restore({ snapshot: saved.snapshot })
  try {
    const [pending] = resumed.state.pending
    if (
      resumed.state.pending.length !== 1 ||
      pending?.type !== 'tool' ||
      pending.id !== saved.call ||
      pending.name !== saved.tool ||
      JSON.stringify(pending.input) !== new TextDecoder().decode(saved.arguments)
    ) {
      throw new Error('Wrong request')
    }

    const value = new TextDecoder().decode(saved.reply)
    console.log(resumed.resolve({ id: saved.call, value }).events) // AB
  } finally {
    resumed.close()
  }
}
```

Only a fresh `acceptEffect` success permits one send. The owner compares the job, call, tool, argument bytes and snapshot before it charges one unit. Never retry a send after an ambiguous result.

An `intent` still needs independent approval. An `uncertain` result means the call may have run. Reconcile at the destination without redispatch. Takeover fences store writes but cannot stop a delayed send. Fence the destination too, or block conflicting work.

The host authenticates the snapshot and binds the tool to the same tenant and destination across restores. Snapshot, JSON argument and reply limits are 16,384, 256 and 512 bytes. Arguments require UTF-8 JSON without unpaired surrogate escapes.

### Deliver a batch in receipt order

Use `checkpointBatch` for two to eight concurrent tool calls at one wait. Grant `16` permits the journal alone. The host checks the snapshot, all pending calls, their arguments and each destination before `acceptBatch`. Only fresh success permits one send per call and charges one unit per call.

`recordReply` appends each reply in delivery order. Wait for all replies before resolving any promise. A takeover with missing replies seals the batch as `uncertain`. Keep the receipts for reconciliation and never repeat a send. Neither journal supports forks.

```ts
// Resolve B first. The replacement owner must deliver A next, without sending either call.
import { Os, Recovery } from 'zembed'
import { javascript } from 'zembed/programs'

const store = Recovery.memory()
const owner = await Os.createStored({ grants: 16, store })
await using vm = await Os.create({ programs: [javascript()] })

const source = `const tasks = [tools.next(0), tools.next(0)]
  const winner = await Promise.race(tasks)
  await tools.edit(winner + '/' + (await Promise.all(tasks)).join(''))`
const cell = vm.js.spawn({ source })

const encode = new TextEncoder()
const calls = cell.state.pending.map((wait, index) => {
  if (wait.type !== 'tool' || wait.name !== 'next' || wait.input !== 0 || wait.id !== index + 1) {
    throw new Error('Denied')
  }

  return { arguments: encode.encode('0'), call: wait.id, tool: wait.name }
})
if (calls.length !== 2) throw new Error('Expected two waits')

const id = 'race'
const request = { calls, id, snapshot: cell.snapshot() }
await owner.checkpointBatch(request)
await owner.acceptBatch(request)
await owner.recordReply({ call: 2, id, reply: encode.encode('B') })
await owner.recordReply({ call: 1, id, reply: encode.encode('A') })

cell.resolve({ id: 2, value: 'B' })
await owner.advanceBatch({ call: 2, id, snapshot: cell.snapshot() })
cell.close()

// After authorized takeover, check the remaining waiter before delivery.
const next = await Os.restoreStored({ grants: 16, store, takeover: true })
const saved = await next.getBatch(id)
if (saved.phase !== 'recorded') throw new Error('Stop and reconcile')

const resumed = vm.js.restore({ snapshot: saved.snapshot })
try {
  for (const { call, reply } of saved.replies.slice(saved.cursor)) {
    const [wait] = resumed.state.pending
    if (
      resumed.state.pending.length !== 1 ||
      wait?.type !== 'tool' ||
      wait.id !== call ||
      wait.name !== 'next' ||
      wait.input !== 0
    ) {
      throw new Error('Wrong wait')
    }

    resumed.resolve({ id: call, value: new TextDecoder().decode(reply) })
    await next.advanceBatch({ call, id, snapshot: resumed.snapshot() })
  }

  console.log(resumed.state.pending) // Proposed edit B/AB. Never dispatch it here.
} finally {
  resumed.close()
}
```

`advanceBatch` saves the next cursor and post-delivery snapshot together. If publication fails, discard the local cell and reload the head. Sorting the suffix by call number can change both the race winner and the next edit.

Each batch snapshot may use up to 20,480 bytes. The single-call argument and reply limits apply per call. The host defines the opaque reply encoding, including rejection. Preserve the VM limits separately. The final delivery seals this batch. A new wait requires separate approval.

### Recover after a process exits

Use a persistent SQLite file instead of `:memory:`. Reserve the connection for the adapter. Keep the same tenant and machine ID across restarts. The machine ID defaults to `default`.

After a crash, authorize replacement separately before passing `takeover: true` to `Os.restoreStored`. A lost reservation still costs one fuel unit. A lower ceiling never refunds work. If an admission reply disappears, call `getJob` with the original job ID instead of repeating `spawn`.

Discard the old owner after release, a failed publication or `ownership-lost`. Never restore a backup over a live store. A custom store must authenticate its tenant, protect checkpoint integrity and atomically compare and replace one head with a fresh token.

### Keep host capabilities separate

Installing programs grants no host authority. Stored jobs cannot open host files, read the environment, contact the network or dispatch callbacks. The store itself belongs to the host. Never pass the store or takeover policy to guest code.

`Os.restore` claims [private files](#stores) and edit receipts, not a job checkpoint. Use `Os.restoreStored` for a stored job. The recovery examples pair `create-js` with `resume-js` for `AB`, or `create-lost` with `resume-lost` for `uncertain`.

The [Zig](https://github.com/wevm/zembed/blob/main/examples/recovery.zig), [Rust](https://github.com/wevm/zembed/blob/main/bindings/rust/examples/recovery.rs) and [TypeScript](https://github.com/wevm/zembed/blob/main/bindings/ts/examples/recovery.ts) examples exchange the same checkpoint. `create` writes the released head to stdout. `resume` reads it from stdin and prints `AB`.

> **Keep the original ID.**
>
> Query the stored job after a lost reply. A new [live job](#jobs) cannot resume its pipe.
