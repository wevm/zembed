/** Fence one portable job with a fresh store token on every transition. @module */
import { RecoveryError } from './Errors.js'
import * as Bridge from './internal/Recovery.js'

/** Only a fresh write transfers ownership. */
export type Exchange =
  | { status: 'conflict' | 'replayed' | 'uncertain' }
  | { status: 'stored'; token: string }

/** Snapshot of a single job at its last local commit. */
export type Job = {
  /** Charged fuel units. */
  readonly fuel: number
  /** Only a running job can make progress. */
  readonly status: 'cancelled' | 'exited' | 'limited' | 'running'
  /** Owned output bytes. */
  readonly stdout: Uint8Array
}

/** Stable machine identity and explicit host policy. */
export type StoredOptions = {
  /** Fuel ceiling from 1 through 1000000. Restore can narrow it. @default 100000 */
  fuel?: number
  /** Bit 1 grants cat and bit 2 grants pipelines. @default 0 */
  grants?: 0 | 1 | 2 | 3
  /** One to 64 ASCII letters, digits, underscores or hyphens. @default 'default' */
  id?: string
  /** Supply a trusted recovery image instead of the bundled wasm. */
  module?: WebAssembly.Module
  /** The host owns the store and its lifetime. */
  store: Store
}

/** A single writer. Overlap rejects with busy. A failed publish invalidates the owner. */
export type Owner = {
  /** Retain a cancelled receipt. */
  cancel(): Promise<void>
  /** Check the store token before inspecting the local checkpoint. */
  getJob(id: string): Promise<Job>
  /** Install the only job this machine can hold, including terminal receipts. */
  spawn(options: Spawn): Promise<void>
  /** Publish a reservation before work, then publish the next checkpoint. */
  step(): Promise<void>
  /** Release ownership for a clean restore. */
  suspend(): Promise<void>
  /** Run until the job reaches a terminal receipt. */
  wait(id: string): Promise<Job>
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
 * const os = await Os.createStored({ grants: 1, store: Recovery.memory() })
 * await os.spawn({ id: 'copy', name: 'cat', stdin: Uint8Array.of(65) })
 * await os.wait('copy')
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
 * import { Recovery } from 'zembed'
 * const store = Recovery.memory()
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
 * Claim a released checkpoint. A live job requires explicit takeover and fresh grants.
 * @example
 * ```ts
 * // Resume after a clean release.
 * import { Os, Recovery } from 'zembed'
 * const store = Recovery.memory()
 * const os = await Os.createStored({ grants: 1, store })
 * await os.spawn({ id: 'copy', name: 'cat', stdin: Uint8Array.of(65) })
 * await os.suspend()
 * const next = await Os.restore({ grants: 1, store })
 * await next.wait('copy')
 * ```
 */
export async function restore(options: restore.Options): Promise<Owner> {
  const { takeover = false, ...policy } = options
  if (typeof takeover !== 'boolean') throw new RecoveryError('invalid')
  return open(policy, takeover ? 7 : 5)
}

/** Restore policy. */
export declare namespace restore {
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
 * import { Recovery } from 'zembed'
 * const db = new Sqlite.DatabaseSync('machines.sqlite')
 * const store = Recovery.sqlite(db)
 * db.close()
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
  const { id = 'default', store } = options
  if (
    Object.keys(options).some((key) => !['fuel', 'grants', 'id', 'module', 'store'].includes(key))
  )
    throw new RecoveryError('not-checkpointable')
  let image: Image | undefined = await Bridge.load(options)
  const initial = op === 0 ? { head: new Uint8Array(), token: null } : await read(store, id)
  if (!initial) throw new RecoveryError('not-found')
  let current = initial
  let busy = false

  async function publish(head: Uint8Array) {
    const options = { expected: current.token, head: head.slice(), id }
    const token = await commit(store, options).catch((error) => {
      image = undefined
      throw error
    })
    current = { head, token }
  }

  async function inspect(bridge: Image, job: string) {
    const row = await read(store, id)
    if (!row || row.token !== current.token) {
      image = undefined
      throw new RecoveryError('ownership-lost')
    }
    if (row.head.length !== current.head.length || row.head.some((b, i) => b !== current.head[i])) {
      image = undefined
      throw new RecoveryError('storage')
    }
    return bridge.inspect(current.head, job)
  }

  async function exclusive<T>(action: (image: Image) => Promise<T>) {
    if (busy) throw new RecoveryError('busy')
    if (!image) throw new RecoveryError('ownership-lost')
    busy = true
    try {
      return await action(image)
    } finally {
      busy = false
    }
  }

  async function step(bridge: Image) {
    await publish(bridge.run(2, current.head))
    await publish(bridge.run(3, current.head))
  }

  await publish(image.run(op, current.head))
  return {
    cancel: () => exclusive((bridge) => publish(bridge.run(8, current.head))),
    getJob: (id) => exclusive((bridge) => inspect(bridge, id)),
    spawn: (options) => exclusive((bridge) => publish(bridge.spawn(current.head, options))),
    step: () => exclusive(step),
    suspend: () =>
      exclusive(async (bridge) => {
        await publish(bridge.run(4, current.head))
        image = undefined
      }),
    wait: (id) =>
      exclusive(async (bridge) => {
        // Each step consumes fuel or seals the receipt on exhaustion.
        for (let i = 0; i <= bridge.fuel + 1; i++) {
          const job = await inspect(bridge, id)
          if (job.status !== 'running') return job
          await step(bridge)
        }
        throw new RecoveryError('limited')
      }),
  }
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
