/** Fence one portable job with a fresh store token on every transition. @module */
import { RecoveryError } from './Errors.js'
import * as Bridge from './internal/Recovery.js'

/** Commit the cell state after delivery of the next recorded reply. */
export type AdvanceBatch = Pick<Checkpoint, 'call' | 'id'> & {
  /** Updated snapshot, 1 through 20480 bytes. */
  snapshot: Uint8Array
}

/** A single round of pending calls and its durable delivery position. */
export type Batch = Readonly<Omit<BatchCheckpoint, 'id'>> & {
  /** Index of the next reply to deliver, or the reply count after the last delivery. */
  readonly cursor: number
  /** Acceptance charges one fuel unit per call. */
  readonly fuel: number
  /** Only intent allows acceptance. Only recorded allows delivery. */
  readonly phase: Cell['phase']
  /** All replies in receipt order, including those the cell already consumed. */
  readonly replies: readonly Readonly<Omit<RecordEffect, 'id'>>[]
}

/** The host checks every pending call against the cell before approval. */
export type BatchCheckpoint = {
  /** Two through eight calls with distinct ids in the original request order. */
  calls: readonly Pick<Checkpoint, 'arguments' | 'call' | 'tool'>[]
  /** Job identifier with the same grammar as the machine id. */
  id: string
  /** Waiting cell snapshot, 1 through 20480 bytes. */
  snapshot: Uint8Array
}

/** The journal entry for one pending JavaScript tool call. */
export type Cell = Readonly<Omit<Checkpoint, 'id'>> & {
  /** Acceptance charges one fuel unit. */
  readonly fuel: number
  /** Never dispatch an uncertain or recorded effect. */
  readonly phase: 'intent' | 'recorded' | 'uncertain'
  /** Owned reply bytes, empty until recorded. */
  readonly reply: Uint8Array
}

/** A manual cell snapshot and the exact request the host authorizes. */
export type Checkpoint = {
  /** Raw JSON input, 1 through 256 bytes. */
  arguments: Uint8Array
  /** Positive 32-bit unsigned call id. */
  call: number
  /** Job identifier with the same grammar as the machine id. */
  id: string
  /** Opaque waiting cell snapshot, 1 through 16384 bytes. */
  snapshot: Uint8Array
  /** Tool identifier with the same grammar as the machine id. */
  tool: string
}

/** Only a fresh write transfers ownership. */
export type Exchange =
  | { status: 'conflict' | 'replayed' | 'uncertain' }
  | { status: 'stored'; token: string }

/** Policy and destination for an independent checkpoint. */
export type Fork = Scope & {
  /** A new machine id in the same store. */
  id: string
}

/** Snapshot of a single job at its last local commit. */
export type Job = {
  /** Charged fuel units. */
  readonly fuel: number
  /** Only a running job can make progress. */
  readonly status: 'cancelled' | 'exited' | 'failed' | 'limited' | 'running'
  /** Owned output bytes. */
  readonly stdout: Uint8Array
}

/** Stable machine identity and explicit host policy. */
export type StoredOptions = {
  /** Fuel ceiling from 1 through 1000000. Restore can narrow it. @default 100000 */
  fuel?: number
  /** Grant mask from Scope. @default 0 */
  grants?: Scope['grants']
  /** One to 64 ASCII letters, digits, underscores or hyphens. @default 'default' */
  id?: string
  /** Supply a trusted recovery image. A base image loads the program image on script demand. */
  module?: WebAssembly.Module
  /** The host owns the store and its lifetime. */
  store: Store
}

/** A single writer. Overlap rejects with busy. A failed publish invalidates the owner. */
export type Owner = {
  /** Authorize all dispatches once. A different request rejects with permission-denied. */
  acceptBatch(options: BatchCheckpoint): Promise<void>
  /** Only a fresh commit permits one host dispatch. A mismatch rejects with permission-denied. */
  acceptEffect(options: Checkpoint): Promise<void>
  /** Approve the exact intent separately first. Only a fresh commit permits one dispatch. */
  acceptPythonFile(options: PythonFileRequest): Promise<void>
  /** Commit one delivery in receipt order after all replies arrive. The last seals the job. */
  advanceBatch(options: AdvanceBatch): Promise<void>
  /** Retain a cancelled receipt. */
  cancel(): Promise<void>
  /** Save one batch without dispatch. Batch jobs cannot fork, step or wait. */
  checkpointBatch(options: BatchCheckpoint): Promise<void>
  /** Journal a pending call without dispatch. Cell jobs cannot fork, step or wait. */
  checkpointCell(options: Checkpoint): Promise<void>
  /** Copy an idle or running checkpoint into an absent machine without changing this owner. */
  fork(options: Fork): Promise<Owner>
  /** Check ownership and read the current snapshot and full receipt order. */
  getBatch(id: string): Promise<Batch>
  /** Check ownership before reading a cell and its effect journal. */
  getCell(id: string): Promise<Cell>
  /** Check the store token before inspecting the local checkpoint. */
  getJob(id: string): Promise<Job>
  /** Check ownership and copy the pending request, or return null if none remains. */
  getPythonFile(id: string): Promise<PythonFile | null>
  /** Seal the accepted call with the host's reply. */
  recordEffect(options: RecordEffect): Promise<void>
  /** Record one accepted result. Takeover before this commit fails the job without replay. */
  recordPythonFile(options: RecordPythonFile): Promise<void>
  /** Append one reply. Takeover seals an incomplete batch as uncertain without replay. */
  recordReply(options: RecordEffect): Promise<void>
  /** Permanently narrow this idle or running machine's grants and fuel ceiling. */
  scope(options: Scope): Promise<void>
  /** Install the only job this machine can hold, including terminal receipts. */
  spawn(options: Spawn): Promise<void>
  /** Require both Python and journal grants (20). File jobs cannot fork. */
  spawnPythonFiles(options: SpawnPythonFiles): Promise<void>
  /** Run without host access. Unsupported source rejects with not-checkpointable. */
  spawnScript(options: SpawnScript): Promise<void>
  /** Publish a reservation before work. A pending file request rejects with busy. */
  step(): Promise<void>
  /** Release ownership for a clean restore. */
  suspend(): Promise<void>
  /** Run until a terminal receipt. A pending file request rejects with busy. */
  wait(id: string): Promise<Job>
}

/** Inspection never authorizes dispatch. */
export type PythonFile = Readonly<Omit<PythonFileRequest, 'id'>> & {
  /** Only an intent can pass the acceptance fence. */
  readonly phase: 'accepted' | 'intent'
}

/** Match the invocation binding and check host policy against every field before acceptance. */
export type PythonFileRequest = Pick<SpawnPythonFiles, 'binding' | 'id'> & {
  /** Positive 32-bit call id. */
  call: number
  /** Exact request bytes, empty for reads. */
  data: Uint8Array
  /** Guest operation. */
  kind: 'append' | 'read' | 'write'
  /** Exact guest path without normalization. */
  path: string
}

/** Result from a single authorized dispatch. */
export type RecordEffect = {
  /** Pending call id. */
  call: number
  /** Cell job identifier. */
  id: string
  /** Opaque reply, 1 through 512 bytes. */
  reply: Uint8Array
}

/** Host result for one file dispatch. */
export type RecordPythonFile = Pick<PythonFileRequest, 'binding' | 'call' | 'id'> & {
  /** Up to 4096 UTF-8 bytes for a successful read, otherwise empty. */
  data: Uint8Array
  /** Report uncertain if the outcome is unknown. */
  status: 'denied' | 'missing' | 'ok' | 'uncertain'
}

/** Intersect with the current policy. The job must retain all required grants. */
export type Scope = {
  /** Total ceiling from 1 through 1000000, at least the fuel already spent. */
  fuel: number
  /** Combine cat (1), pipe (3), python (4), sh (8) and journal (16), never dispatch. */
  grants:
    | 0
    | 1
    | 2
    | 3
    | 4
    | 5
    | 6
    | 7
    | 8
    | 9
    | 10
    | 11
    | 12
    | 13
    | 14
    | 15
    | 16
    | 17
    | 18
    | 19
    | 20
    | 21
    | 22
    | 23
    | 24
    | 25
    | 26
    | 27
    | 28
    | 29
    | 30
    | 31
}

/** Finite, portable input. No ambient commands or file descriptors. */
export type Spawn = {
  /** Job identifier with the same grammar as the machine id. */
  id: string
  /** A byte copy or a pipeline of two copies. */
  name: 'cat' | 'pipe'
  /** At most 4096 bytes. */
  stdin: Uint8Array
}

/** Bind a portable Python job to a trusted invocation. */
export type SpawnPythonFiles = Pick<Spawn, 'id'> & {
  /** Nonzero 32-byte token authenticating tenant, workspace, source and revision. */
  binding: Uint8Array
  /** Allow read intents. */
  read: boolean
  /** Python source, 1 through 4096 UTF-8 bytes. */
  source: string
  /** Allow write and append intents. */
  write: boolean
}

/** Portable script with no stdin or host capabilities. */
export type SpawnScript = {
  /** Job identifier with the same grammar as the machine id. */
  id: string
  /** Interpreter in the recovery image. */
  name: 'python' | 'sh'
  /** At most 4096 bytes. */
  source: Uint8Array
}

/** One linearizable head per machine. Tokens must never repeat for that machine. */
export type Store = {
  /** Atomically install exact bytes from the expected token. Null requires absence. */
  compareExchange(options: {
    expected: string | null
    head: Uint8Array
    id: string
  }): Promise<Exchange>
  /** Return a consistent pair with owned bytes, or null only for absence. */
  load(id: string): Promise<{ head: Uint8Array; token: string } | null>
}

/**
 * Create a dedicated stored owner. An existing machine rejects with ownership-lost.
 * @example
 * ```ts
 * // Start a portable copy.
 * import { Os, Recovery } from 'zembed'
 *
 * const os = await Os.createStored({ grants: 1, store: Recovery.memory() })
 *
 * await os.spawn({ id: 'copy', name: 'cat', stdin: new TextEncoder().encode('hello') })
 * const job = await os.wait('copy')
 *
 * console.log(new TextDecoder().decode(job.stdout))
 * ```
 */
export function createStored(options: StoredOptions): Promise<Owner> {
  return open(options, 0)
}

/**
 * Keep heads in this instance only. It cannot survive process exit.
 * @example
 * ```ts
 * // Hold checkpoints in memory.
 * import { Os, Recovery } from 'zembed'
 *
 * const store = Recovery.memory()
 * const os = await Os.createStored({ grants: 1, id: 'session', store })
 *
 * await os.spawn({ id: 'copy', name: 'cat', stdin: new TextEncoder().encode('hello') })
 * await os.suspend()
 *
 * console.log((await store.load('session')) !== null)
 * ```
 */
export function memory(): Store {
  const heads = new Map<string, { head: Uint8Array; token: string }>()
  return {
    async compareExchange(options) {
      const { expected, head, id } = options
      if ((heads.get(id)?.token ?? null) !== expected) return { status: 'conflict' }
      const token = String(BigInt(expected ?? '0') + 1n)
      heads.set(id, { head: new Uint8Array(head), token })
      return { status: 'stored', token }
    },
    async load(id) {
      const row = heads.get(id)
      return row ? { head: row.head.slice(), token: row.token } : null
    },
  }
}

/**
 * Claim a released checkpoint. The store supplies bytes, not grants.
 * Supply fresh grants for the job and request takeover if the previous owner did not suspend.
 * @example
 * ```ts
 * // Resume after a clean release.
 * import { Os, Recovery } from 'zembed'
 *
 * const store = Recovery.memory()
 * const os = await Os.createStored({ grants: 1, store })
 *
 * await os.spawn({ id: 'copy', name: 'cat', stdin: new TextEncoder().encode('hello') })
 * await os.suspend()
 *
 * const next = await Os.restoreStored({ grants: 1, store })
 * const job = await next.wait('copy')
 *
 * console.log(new TextDecoder().decode(job.stdout))
 * ```
 */
export async function restoreStored(options: restoreStored.Options): Promise<Owner> {
  const { takeover = false, ...policy } = options
  if (typeof takeover !== 'boolean') throw new RecoveryError('invalid')
  return open(policy, takeover ? 7 : 5)
}

/** Restore policy. */
export declare namespace restoreStored {
  /** A replacement must explicitly fence an owner that did not suspend. */
  type Options = StoredOptions & {
    /** Charge outstanding reservations and replace the owner. @default false */
    takeover?: boolean
  }
}

/**
 * Borrow a dedicated SQLite connection in autocommit mode. The caller closes it.
 * @example
 * ```ts
 * // Keep a durable machine in a local file.
 * import * as Sqlite from 'node:sqlite'
 * import { Os, Recovery } from 'zembed'
 *
 * using db = new Sqlite.DatabaseSync('machines.sqlite')
 * const store = Recovery.sqlite(db)
 * const os = await Os.createStored({ grants: 1, id: 'session', store })
 *
 * await os.spawn({ id: 'copy', name: 'cat', stdin: new TextEncoder().encode('hello') })
 * await os.suspend()
 *
 * console.log((await store.load('session')) !== null)
 * ```
 */
export function sqlite(db: sqlite.Database): Store {
  if (db.isTransaction !== false) throw new RecoveryError('storage')
  db.exec(`PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS zembed_heads(
      id TEXT PRIMARY KEY, token TEXT NOT NULL, head BLOB NOT NULL)`)
  const create = db.prepare('INSERT INTO zembed_heads VALUES(?,?,?) ON CONFLICT(id) DO NOTHING')
  const read = db.prepare('SELECT token,head FROM zembed_heads WHERE id=?')
  const write = db.prepare('UPDATE zembed_heads SET token=?,head=? WHERE id=? AND token=?')

  return {
    async compareExchange(options) {
      if (db.isTransaction) throw new RecoveryError('storage')
      const { expected, head, id } = options
      const token = crypto.randomUUID()
      const result =
        expected === null ? create.run(id, token, head) : write.run(token, head, id, expected)
      return result.changes ? { status: 'stored', token } : { status: 'conflict' }
    },
    async load(id) {
      if (db.isTransaction) throw new RecoveryError('storage')
      const row = read.get(id)
      if (!row) return null
      if (!(row.head instanceof Uint8Array) || typeof row.token !== 'string')
        throw new RecoveryError('storage')
      return { head: row.head, token: row.token }
    },
  }
}

/** Structural SQLite contract without a Node dependency. */
export declare namespace sqlite {
  /** Synchronous connection such as Node's DatabaseSync. */
  type Database = {
    /** Initialize the schema. */
    exec(sql: string): void
    /** Reject commits a caller could roll back. */
    readonly isTransaction: boolean
    /** Prepare one atomic statement. */
    prepare(sql: string): {
      get(id: string): Record<string, unknown> | undefined
      run(...values: readonly (string | Uint8Array)[]): { changes: bigint | number }
    }
  }
}

type Image = Awaited<ReturnType<typeof Bridge.load>>

async function commit(store: Store, options: Parameters<Store['compareExchange']>[0]) {
  try {
    const result = await store.compareExchange(options)
    if (
      result?.status !== 'stored' ||
      !result.token ||
      typeof result.token !== 'string' ||
      result.token === options.expected
    )
      throw new RecoveryError('ownership-lost')
    return result.token
  } catch (cause) {
    if (cause instanceof RecoveryError) throw cause
    throw new RecoveryError('storage', { cause })
  }
}

async function open(options: StoredOptions, op: 0 | 5 | 7): Promise<Owner> {
  const { store } = options
  if (
    Object.keys(options).some((key) => !['fuel', 'grants', 'id', 'module', 'store'].includes(key))
  )
    throw new RecoveryError('not-checkpointable')
  const image = await Bridge.load(options)
  const initial = op === 0 ? { head: new Uint8Array(), token: null } : await read(store, image.id)
  if (!initial) throw new RecoveryError('not-found')
  const head = await image.admit(initial.head, { op })
  return install(image, { expected: initial.token, head, store })
}

function guard(image: Image | undefined) {
  let busy = false

  return {
    async exclusive<T>(action: (image: Image) => Promise<T>) {
      if (busy) throw new RecoveryError('busy')
      if (!image) throw new RecoveryError('ownership-lost')
      busy = true
      try {
        return await action(image)
      } finally {
        busy = false
      }
    },
    release() {
      image = undefined
    },
  }
}

type Proposal = { expected: string | null; head: Uint8Array; store: Store }

async function install(bridge: Image, options: Proposal): Promise<Owner> {
  const { expected, head, store } = options
  const { id } = bridge
  const token = await commit(store, { expected, head: head.slice(), id })
  let current = { head, token }
  const { exclusive, release } = guard(bridge)

  async function publish(head: Uint8Array) {
    const options = { expected: current.token, head: head.slice(), id }
    const token = await commit(store, options).catch((error) => {
      release()
      throw error
    })
    current = { head, token }
  }

  async function fence() {
    const row = await read(store, id)
    if (!row || row.token !== current.token) {
      release()
      throw new RecoveryError('ownership-lost')
    }
    if (row.head.length !== current.head.length || row.head.some((b, i) => b !== current.head[i])) {
      release()
      throw new RecoveryError('storage')
    }
    return current.head
  }

  async function step(bridge: Image) {
    await publish(bridge.run(current.head, { op: 2 }))
    try {
      await publish(bridge.run(current.head, { op: 3 }))
    } catch (error) {
      // Only a fresh takeover can continue after a failed reserved step.
      release()
      throw error
    }
  }

  return {
    acceptBatch: (options) =>
      exclusive(async (bridge) => {
        const request = Bridge.batch(options, 19)
        await publish(bridge.run(await fence(), request))
      }),
    acceptEffect: (options) =>
      exclusive(async (bridge) => {
        const request = Bridge.checkpoint(options)
        await publish(bridge.accept(await fence(), request))
      }),
    acceptPythonFile: (options) =>
      exclusive(async (bridge) => {
        const request = Bridge.acceptPythonFile(options)
        await publish(bridge.run(await fence(), request))
      }),
    advanceBatch: (options) =>
      exclusive((bridge) => publish(bridge.run(current.head, Bridge.advance(options)))),
    cancel: () => exclusive((bridge) => publish(bridge.run(current.head, { op: 8 }))),
    checkpointBatch: (options) =>
      exclusive(async (bridge) =>
        publish(await bridge.admit(current.head, Bridge.batch(options, 18))),
      ),
    checkpointCell: (options) =>
      exclusive(async (bridge) =>
        publish(await bridge.admit(current.head, Bridge.checkpoint(options))),
      ),
    fork: (options) =>
      exclusive(async (bridge) => {
        const policy = narrow(options, 'fork')
        const job = options.id
        if (typeof job !== 'string') throw new RecoveryError('invalid')
        const head = bridge.run(await fence(), { job, op: 11, policy })
        const child = await Bridge.load({ ...policy, id: job, module: bridge.module, store })
        return install(child, { expected: null, head, store })
      }),
    getBatch: (id) => exclusive(async (bridge) => bridge.batch(await fence(), id)),
    getCell: (id) => exclusive(async (bridge) => bridge.cell(await fence(), id)),
    getJob: (id) => exclusive(async (bridge) => bridge.inspect(await fence(), id)),
    getPythonFile: (id) => exclusive(async (bridge) => bridge.pythonFile(await fence(), id)),
    recordEffect: (options) =>
      exclusive((bridge) => publish(bridge.run(current.head, Bridge.record(options, 16)))),
    recordPythonFile: (options) =>
      exclusive((bridge) => publish(bridge.run(current.head, Bridge.recordPythonFile(options)))),
    recordReply: (options) =>
      exclusive((bridge) => publish(bridge.run(current.head, Bridge.record(options, 20)))),
    scope: (options) =>
      exclusive((bridge) => {
        const policy = narrow(options, 'scope')
        return publish(bridge.run(current.head, { op: 10, policy }))
      }),
    spawn: (options) => exclusive((bridge) => publish(bridge.spawn(current.head, options))),
    spawnPythonFiles: (options) =>
      exclusive(async (bridge) =>
        publish(await bridge.admit(current.head, Bridge.spawnPythonFiles(options))),
      ),
    spawnScript: (options) =>
      exclusive(async (bridge) => publish(await bridge.spawnScript(current.head, options))),
    step: () => exclusive(step),
    suspend: () =>
      exclusive(async (bridge) => {
        await publish(bridge.run(current.head, { op: 4 }))
        release()
      }),
    wait: (id) =>
      exclusive(async (bridge) => {
        // Each step consumes fuel or seals the receipt on exhaustion.
        for (let i = 0; i <= bridge.fuel + 1; i++) {
          const job = bridge.inspect(await fence(), id)
          if (job.status !== 'running') return job
          await step(bridge)
        }
        throw new RecoveryError('limited')
      }),
  }
}

function narrow(options: Scope, action: 'fork' | 'scope'): Scope {
  if (!options || typeof options !== 'object') throw new RecoveryError('invalid')
  const allowed = action === 'fork' ? ['fuel', 'grants', 'id'] : ['fuel', 'grants']
  if (Object.keys(options).some((key) => !allowed.includes(key)))
    throw new RecoveryError('not-checkpointable')
  return { fuel: options.fuel, grants: options.grants }
}

async function read(store: Store, id: string) {
  try {
    const row = await store.load(id)
    if (row === null) return null
    if (!(row?.head instanceof Uint8Array) || !row.token || typeof row.token !== 'string')
      throw new RecoveryError('storage')
    return row
  } catch (cause) {
    throw new RecoveryError('storage', { cause })
  }
}
