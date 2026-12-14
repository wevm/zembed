/** One-hop HTTPS transport and durable effects for a scoped machine. @module */
import * as Internal from './internal/Net.js'
import { HostError } from './Os.js'

/** Effective network access for one view. */
export type Capabilities = {
  /** Exact names that the planner may admit. */
  readonly hosts: readonly string[]
  /** Methods supported by the host, not by guest JavaScript. */
  readonly methods: readonly Method[]
}

/** A host must refuse a different binding or plan for the same id and hop. */
export type Effect = {
  /** Stable transport and service identity, never a credential. */
  readonly binding: string
  /** Absolute scoped send ceiling. Check only for new claims, never as part of identity. */
  readonly ceiling: number
  /** Zero for the original request. */
  readonly hop: number
  /** Caller identity for the whole exchange. */
  readonly id: string
  /** Exact planner output as JSON, including the hexadecimal request body. */
  readonly plan: string
}

/** Ordered fields, including repeated names. */
export type Headers = readonly (readonly [string, string])[]

/** The host owns destination-specific credentials and persistent storage. */
export type Host = {
  /** Change when the service or credential selection changes. */
  binding: string
  /** Reserve atomically. Return uncertain for pending claims and conflict for changed inputs. */
  claim(
    effect: Effect,
  ): Promise<{ status: 'conflict' | 'fresh' | 'uncertain' } | { status: 'saved'; outcome: Outcome }>
  /** Send exactly one hop without retries or redirects. Bound reads and honor cancellation. */
  fetch(request: Hop): Promise<Reply>
  /** Persist the outcome before resolving. Reject on any conflict. */
  finish(effect: Effect, outcome: Outcome): Promise<void>
  /** Advertise only methods the transport preserves. */
  methods: readonly Method[]
  /** Supply the planner instead of loading the packaged image. */
  module?: WebAssembly.Module
}

/** An approved destination. No guest-supplied redirect policy reaches the transport. */
export type Hop = {
  /** Binary payload. */
  body: Uint8Array
  /** Earlier of the job and exchange deadlines on the performance.now() clock. */
  deadline: number
  /** Ordered request fields. */
  headers: Headers
  /** Remaining response body budget, including redirect bodies. */
  maxResponseBytes: number
  /** Approved verb. */
  method: Method
  /** Aborts on owner close, caller cancellation or timeout. */
  signal: AbortSignal
  /** Approved absolute HTTPS URL. */
  url: string
}

/** Utility methods. JavaScript receives only GET. */
export type Method = 'GET' | 'HEAD' | 'POST' | 'PUT'

/** Direct network operations, independent of installed programs. */
export type Net = {
  /** Return HTTP errors as responses. Policy, transport and journal failures throw Os.HostError. */
  request(options: Request): Promise<Response>
}

/** Journal one hop, never exception text or credentials. */
export type Outcome =
  | { error: 'cancelled' | 'limit' | 'timeout' | 'transport' }
  | { response: Reply }

/**
 * One host response without credentials or other host-only fields.
 * Protocol, reason and all header names and values share a 16,384-byte UTF-8 budget.
 */
export type Reply = {
  /** Raw response body. */
  body: Uint8Array
  /** Preserve up to 64 ordered pairs, including repeated fields. */
  headers: Headers
  /** HTTP protocol version. */
  protocol: string
  /** Status phrase, empty when absent. */
  reason: string
  /** HTTP status code, including non-2xx responses. */
  status: number
}

/** A caller supplies either a direct request or a utility invocation. */
export type Request = {
  /** Absolute job deadline on the performance.now() clock. */
  deadline?: number
  /** Unique exchange identifier up to 256 UTF-8 bytes. Reuse only to resume the same operation. */
  id: string
  /** At most ten. @default 5 */
  maxRedirects?: number
  /** Aggregate request body budget up to 1 MiB. @default 65536 */
  maxRequestBytes?: number
  /** Aggregate response body budget up to 1 MiB. @default 65536 */
  maxResponseBytes?: number
  /** Caller cancellation or job deadline. */
  signal?: AbortSignal
  /** Whole exchange timeout up to 60 seconds. @default 10000 */
  timeoutMs?: number
} & (
  | {
      /** Arguments including the command name. */
      argv: readonly string[]
      /** Binary standard input. */
      stdin?: Uint8Array
      url?: never
    }
  | {
      argv?: never
      /** Binary payload. */
      body?: Uint8Array
      /** Follow authorized redirects. @default false */
      follow?: boolean
      /** Ordered request fields. @default [] */
      headers?: Headers
      /** Explicit HTTP verb. */
      method: Method
      /** Absolute HTTPS URL. */
      url: string
    }
)

/** Final response after any approved redirects. */
export type Response = Reply & {
  /** Number of redirects followed. */
  redirects: number
  /** Final approved URL. */
  url: string
}

/** Host-owned callbacks for one persistent network owner. */
export type Journal = Pick<Host, 'claim' | 'finish'> & {
  /** Close the dedicated connection after all callers stop. */
  close(): void
  /** Close at scope exit. */
  [Symbol.dispose](): void
}

/** Open an existing owner unless creation explicitly supplies its lifetime ceiling. */
export type SqliteOptions = {
  /** Create once with this maximum number of fresh hops. Duplicate creation fails. */
  create?: number
  /** Stable tenant and machine identity, up to 256 UTF-8 bytes. */
  owner: string
  /** Trusted local database path, never a guest path. */
  path: string
}

const decoder = new TextDecoder('utf-8', { fatal: true })

function encode(outcome: Outcome) {
  if ('error' in outcome) return JSON.stringify(outcome)
  const { body, ...fields } = outcome.response
  return JSON.stringify({ response: { ...fields, body: Internal.hex(body) } })
}

function decode(bytes: Uint8Array): Outcome {
  const value = JSON.parse(decoder.decode(bytes))
  if ('error' in value) return { error: value.error }
  const { body, ...fields } = value.response
  if (typeof body !== 'string' || body.length > 2 << 20) throw new HostError('corrupt')
  return { response: { ...fields, body: Internal.binary(body) } }
}

/**
 * Reserve quota and a hop in one SQLite commit before dispatch. Node only.
 * Reopen the same trusted database after a crash. Never replace a missing journal.
 * @example
 * ```ts
 * // Record a cancelled hop and check its receipt.
 * import { Net } from 'zembed'
 *
 * using journal = Net.sqlite({ create: 100, owner: 'project', path: 'net.db' })
 * const effect = {
 *   binding: 'catalog',
 *   ceiling: 100,
 *   hop: 0,
 *   id: 'lookup',
 *   plan: JSON.stringify({ method: 'GET', url: 'https://example.org/items' }),
 * }
 *
 * const claim = await journal.claim(effect)
 * if (claim.status === 'fresh') await journal.finish(effect, { error: 'cancelled' })
 *
 * console.log((await journal.claim(effect)).status)
 * ```
 */
export function sqlite(options: SqliteOptions): Journal {
  const { create, owner, path } = options
  const encoder = new TextEncoder()
  if (
    typeof owner !== 'string' ||
    !owner ||
    !owner.isWellFormed() ||
    encoder.encode(owner).length > 256
  )
    throw new HostError('invalid')
  if (
    typeof path !== 'string' ||
    !path ||
    path === ':memory:' ||
    path.startsWith('file:') ||
    path.includes('\0')
  )
    throw new HostError('invalid-path')
  if (create !== undefined && (!Number.isInteger(create) || create < 0 || create > 0xffffffff))
    throw new HostError('limit')
  const node = globalThis.process
  const driver = node?.getBuiltinModule?.('node:sqlite')
  if (!driver) throw new HostError('unsupported')
  if (create === undefined && !node.getBuiltinModule('node:fs').existsSync(path))
    throw new HostError('not-found')
  const db = (() => {
    try {
      return new driver.DatabaseSync(path)
    } catch {
      throw new HostError('storage')
    }
  })()
  const key = encoder.encode(owner)
  try {
    db.exec('PRAGMA busy_timeout=5000; PRAGMA synchronous=FULL')
    if (db.prepare('PRAGMA journal_mode=WAL').get()?.journal_mode !== 'wal')
      throw new HostError('storage')
    if (create !== undefined) {
      db.exec(`BEGIN IMMEDIATE;
        CREATE TABLE IF NOT EXISTS zembed_net_owners(
        owner BLOB PRIMARY KEY, ceiling INTEGER NOT NULL, used INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS zembed_net_hops(
        owner BLOB, id BLOB, hop INTEGER, binding BLOB NOT NULL, plan BLOB NOT NULL,
        outcome BLOB, PRIMARY KEY(owner,id,hop)) WITHOUT ROWID`)
      if (
        !db.prepare('INSERT OR IGNORE INTO zembed_net_owners VALUES(?,?,0)').run(key, create)
          .changes
      )
        throw new HostError('already-exists')
    }
    const check = db.prepare(`SELECT 1 FROM zembed_net_owners WHERE owner=?
      AND used BETWEEN 0 AND ceiling AND ceiling BETWEEN 0 AND 4294967295`)
    if (!check.get(key)) throw new HostError('not-found')
    const journal = callbacks(db, key)
    if (create !== undefined) db.exec('COMMIT')
    return journal
  } catch (error) {
    db.close()
    throw error instanceof HostError ? error : new HostError('storage')
  }
}

function callbacks(db: import('node:sqlite').DatabaseSync, owner: Uint8Array): Journal {
  const encoder = new TextEncoder()
  // One MiB in hex, plus 128 KiB for escaped response metadata.
  const read = db.prepare(`SELECT binding=? AND plan=? AS matches,
    CASE WHEN length(outcome)<=2228224 THEN outcome END AS outcome
    FROM zembed_net_hops WHERE owner=? AND id=? AND hop=?`)
  const reserve = db.prepare(`UPDATE zembed_net_owners SET used=used+1
    WHERE owner=? AND used<ceiling AND used<?`)
  const insert = db.prepare('INSERT INTO zembed_net_hops VALUES(?,?,?,?,?,NULL)')
  const save = db.prepare(`UPDATE zembed_net_hops SET outcome=? WHERE owner=? AND id=? AND hop=?
    AND binding=? AND plan=? AND outcome IS NULL`)
  function close() {
    if (db.isOpen) db.close()
  }
  return {
    async claim(effect) {
      if (db.isTransaction) throw new HostError('uncertain')
      const { ceiling, hop } = effect
      const id = encoder.encode(effect.id)
      const binding = encoder.encode(effect.binding)
      const plan = encoder.encode(effect.plan)
      // A committed row needs no writer lock. Only a second miss under that lock can reserve.
      const prior = read.get(binding, plan, owner, id, hop)
      if (!prior) db.exec('BEGIN IMMEDIATE')
      try {
        const row = prior ?? read.get(binding, plan, owner, id, hop)
        if (row) {
          if (!row.matches) return { status: 'conflict' }
          if (!(row.outcome instanceof Uint8Array)) return { status: 'uncertain' }
          return { outcome: decode(row.outcome), status: 'saved' }
        }
        if (!reserve.run(owner, ceiling).changes)
          return { outcome: { error: 'limit' }, status: 'saved' }
        if (insert.run(owner, id, hop, binding, plan).changes !== 1) return { status: 'uncertain' }
        db.exec('COMMIT')
        return { status: 'fresh' }
      } finally {
        if (db.isTransaction) db.exec('ROLLBACK')
      }
    },
    close,
    async finish(effect, outcome) {
      if (db.isTransaction) throw new HostError('uncertain')
      const { binding, hop, id, plan } = effect
      const result = save.run(
        encoder.encode(encode(outcome)),
        owner,
        encoder.encode(id),
        hop,
        encoder.encode(binding),
        encoder.encode(plan),
      )
      if (result.changes !== 1) throw new HostError('uncertain')
    },
    [Symbol.dispose]: close,
  }
}
