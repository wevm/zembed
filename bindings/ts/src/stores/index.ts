/** One trusted tenant per store. The caller owns the SQLite connection. @module */
import type { Block, Store } from '../Os.js'
import { HostError } from '../Os.js'

export { indexedDb } from './IndexedDb.js'

const encoder = new TextEncoder()

function equal(a: Uint8Array, b: Uint8Array) {
  return a.length === b.length && a.every((byte, i) => byte === b[i])
}

type Entry = { body: Uint8Array; previous: Uint8Array | null; token: number }

// The two latest authenticated envelopes are the witnesses. A retry never acquires a token.
function exchange(
  current: Entry | undefined,
  options: Parameters<Store['compareExchangeHead']>[0],
) {
  const token = current?.token ?? 0
  const parent = options.expected === null ? 0 : Number(options.expected)
  if (options.expected === null) {
    if (options.expectedHead !== null) throw new HostError('unsupported')
  } else if (
    !(options.expectedHead instanceof Uint8Array) ||
    !Number.isSafeInteger(parent) ||
    parent < 1 ||
    String(parent) !== options.expected
  )
    throw new HostError('unsupported')
  if (parent !== token) {
    const winner = (() => {
      if (parent === token - 1) return current?.body
      if (parent === token - 2) return current?.previous
      return undefined
    })()
    if (!winner) return { status: 'uncertain' } as const
    return { status: equal(winner, options.head) ? 'replayed' : 'conflict' } as const
  }
  if (current && options.expectedHead && !equal(current.body, options.expectedHead))
    return { status: 'conflict' } as const
  if (!Number.isSafeInteger(token + 1)) throw new HostError('limit')
  return { status: 'stored', token: String(token + 1) } as const
}

/**
 * Retain a private volume across owners in this process only. Each call starts empty.
 * @example
 * ```ts
 * // Share a file across machines in one process.
 * import { Os } from 'zembed'
 * import { memory } from 'zembed/stores'
 *
 * const store = memory()
 * await using os = await Os.create({ store })
 *
 * await os.fs.writeText({ path: 'log', text: 'ready' })
 *
 * await using next = await Os.restore({ store })
 * console.log((await next.fs.readText({ path: 'log' })).text)
 * ```
 */
export function memory(): Store {
  const blocks = new Map<string, Map<string, Uint8Array>>()
  const heads = new Map<string, Entry>()
  let retained = 0

  function insert(id: string, batch: readonly Block[]) {
    if (!blocks.has(id) && blocks.size >= 1024) throw new HostError('limit')
    const rows = blocks.get(id) ?? new Map<string, Uint8Array>()
    blocks.set(id, rows)
    for (const { data, digest } of batch) {
      const name = digest.join(',')
      const previous = rows.get(name)
      if (previous) {
        if (!equal(previous, data)) throw new HostError('corrupt')
        continue
      }
      if (retained + data.length + 64 > 256 << 20) throw new HostError('limit')
      rows.set(name, new Uint8Array(data))
      retained += data.length + 64
    }
  }

  return {
    async compareExchangeHead(options) {
      const { id } = options
      const current = heads.get(id)
      const result = exchange(current, options)
      if (result.status !== 'stored') return result
      insert(id, options.blocks)
      heads.set(id, {
        body: new Uint8Array(options.head),
        previous: current?.body ?? null,
        token: Number(result.token),
      })
      return result
    },
    key: crypto.getRandomValues(new Uint8Array(32)),
    async load(id) {
      const entry = heads.get(id)
      return entry ? { head: new Uint8Array(entry.body), token: String(entry.token) } : null
    },
    async readBlock(options) {
      const data = blocks.get(options.id)?.get(options.digest.join(','))
      if (!data) throw new HostError('corrupt')
      return new Uint8Array(data)
    },
    async writeBlocks(options) {
      insert(options.id, options.blocks)
    },
  }
}

/**
 * Open a dedicated local database with WAL and FULL sync. Run blocking SQLite off the driver loop.
 * Keep the authentication key outside the file. Storage errors never fall back to memory.
 * @example
 * ```ts
 * // Store a private file with a host key.
 * import * as Sqlite from 'node:sqlite'
 * import { Os } from 'zembed'
 * import { sqlite } from 'zembed/stores'
 *
 * const key = process.env.STORE_KEY
 * if (!key) throw new Error('Set STORE_KEY to a 32-byte key in hex.')
 *
 * using db = new Sqlite.DatabaseSync('project.db')
 * await using os = await Os.create({
 *   store: sqlite(db, { key: Buffer.from(key, 'hex') }),
 * })
 *
 * await os.fs.writeText({ path: 'log', text: 'ready' })
 * console.log((await os.fs.readText({ path: 'log' })).text)
 * ```
 */
export function sqlite(db: sqlite.Database, options: sqlite.Options): Store {
  if (!(options.key instanceof Uint8Array) || options.key.length !== 32)
    throw new HostError('unsupported')
  if (db.isTransaction) throw new HostError('storage')
  db.exec('PRAGMA busy_timeout=5000')
  if (db.prepare('PRAGMA journal_mode=WAL').get()?.journal_mode !== 'wal')
    throw new HostError('storage')
  db.exec(`PRAGMA synchronous=FULL;
    CREATE TABLE IF NOT EXISTS zembed_heads(
      id BLOB PRIMARY KEY, token INTEGER NOT NULL, body BLOB NOT NULL, previous BLOB);
    CREATE TABLE IF NOT EXISTS zembed_blocks(
      id BLOB, digest BLOB, data BLOB NOT NULL, PRIMARY KEY(id,digest)) WITHOUT ROWID;`)
  const select = db.prepare('SELECT token,body,previous FROM zembed_heads WHERE id=?')
  const read = db.prepare('SELECT data FROM zembed_blocks WHERE id=? AND digest=?')
  const insert = db.prepare(
    'INSERT INTO zembed_blocks VALUES(?,?,?) ON CONFLICT(id,digest) DO NOTHING',
  )
  const install = db.prepare(`INSERT INTO zembed_heads VALUES(?,?,?,NULL) ON CONFLICT(id) DO UPDATE
    SET token=excluded.token,previous=body,body=excluded.body`)

  function load(id: Uint8Array): Entry | undefined {
    const row = select.get(id)
    if (!row) return undefined
    const { body, previous, token } = row
    if (
      !(body instanceof Uint8Array) ||
      !(previous === null || previous instanceof Uint8Array) ||
      typeof token !== 'number' ||
      !Number.isSafeInteger(token) ||
      token < 1
    )
      throw new HostError('corrupt')
    return { body, previous, token }
  }
  function get(id: Uint8Array, digest: Uint8Array) {
    const bytes = read.get(id, digest)?.data
    if (!(bytes instanceof Uint8Array)) throw new HostError('corrupt')
    return bytes
  }
  function write(id: Uint8Array, batch: readonly Block[]) {
    for (const { data, digest } of batch)
      if (!insert.run(id, digest, data).changes && !equal(get(id, digest), data))
        throw new HostError('corrupt')
  }
  function transaction<T>(fn: () => T) {
    db.exec('BEGIN IMMEDIATE')
    try {
      const result = fn()
      db.exec('COMMIT')
      return result
    } catch (error) {
      if (db.isTransaction) db.exec('ROLLBACK')
      throw error
    }
  }
  return {
    async compareExchangeHead(options) {
      const id = encoder.encode(options.id)
      return transaction(() => {
        const result = exchange(load(id), options)
        if (result.status !== 'stored') return result
        write(id, options.blocks)
        install.run(id, Number(result.token), options.head)
        return result
      })
    },
    key: new Uint8Array(options.key),
    async load(id) {
      const entry = load(encoder.encode(id))
      return entry ? { head: entry.body, token: String(entry.token) } : null
    },
    async readBlock(options) {
      return get(encoder.encode(options.id), options.digest)
    },
    async writeBlocks(options) {
      transaction(() => write(encoder.encode(options.id), options.blocks))
    },
  }
}

/** The adapter accepts a dedicated synchronous SQLite connection. */
export declare namespace sqlite {
  /** The host closes this database after all owners release it. */
  type Database = {
    /** Execute SQL on this connection. */
    exec(sql: string): void
    /** Whether a transaction needs rollback. */
    readonly isTransaction: boolean
    /** Prepare positional parameters. */
    prepare(sql: string): {
      get(...args: (number | Uint8Array)[]): Record<string, unknown> | undefined
      run(...args: (number | Uint8Array)[]): { changes: number | bigint }
    }
  }
  /** A single authenticated tenant per database. */
  type Options = {
    /** Stable random 32-byte key. This authenticates data without encrypting it. */
    key: Uint8Array
  }
}
