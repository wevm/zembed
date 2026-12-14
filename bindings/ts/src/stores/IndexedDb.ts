/**
 * Browser persistence for the opaque heads and immutable blocks in specs/core/005-store.
 * @module
 */

import type { Store } from '../Os.js'

type Block = { data: Uint8Array; digest: Uint8Array }
type Batch = { blocks: readonly Block[]; id: string }
type Head = { head: Uint8Array; token: string }
type Proposal = Parameters<Store['compareExchangeHead']>[0]
type Exchange =
  | { status: 'stored'; token: string }
  | { status: 'conflict' | 'replayed' | 'uncertain' }
type Row = Head & { witnesses: readonly string[] }

/**
 * Open one dedicated database per tenant. The host supplies the same secret on each open.
 * Reject invalid input, damaged records and aborted transactions. Close after the last owner.
 *
 * @example
 * ```ts
 * // Create a private volume in a new browser database.
 * import { Os } from 'zembed'
 * import { indexedDb } from 'zembed/stores'
 *
 * const store = await indexedDb({
 *   key: crypto.getRandomValues(new Uint8Array(32)),
 *   name: 'agent',
 * })
 *
 * try {
 *   await using os = await Os.create({ store })
 *
 *   await os.fs.writeText({ path: 'log', text: 'ready' })
 *   console.log((await os.fs.readText({ path: 'log' })).text)
 * } finally {
 *   store.close()
 * }
 * ```
 */
export async function indexedDb(options: indexedDb.Options): Promise<indexedDb.Store> {
  const { name } = options
  if (!validId(name)) throw new TypeError('invalid-name')
  const key = copy(options.key, 32)
  const db = await openDatabase(name)
  db.onversionchange = () => db.close()

  return {
    close: () => db.close(),
    async compareExchangeHead(options) {
      const { expected, id } = options
      if (expected !== null && !validToken(expected)) throw new TypeError('bad-token')
      if ((expected === null) !== (options.expectedHead === null)) throw new TypeError('bad-parent')
      if (options.head.length > 4096 || (options.expectedHead?.length ?? 0) > 4096)
        throw new RangeError('head-limit')
      const expectedHead = expected === null ? null : copy(options.expectedHead)
      const head = copy(options.head)
      const [blocks, digest, prior] = await Promise.all([
        prepare(options),
        hash(head),
        load(db, id),
      ])

      if ((prior?.token ?? null) !== expected) return classify(prior, { digest, expected })
      if (prior && expectedHead && !equal(prior.head, expectedHead)) return { status: 'conflict' }
      const current = BigInt(expected ?? '0')
      if (current === maxToken) throw new Error('token-exhausted')
      const token = String(current + 1n)
      const witnesses = prior ? [digest, prior.witnesses[0]] : [digest]
      const winner = await transaction(db, {
        mode: 'readwrite',
        stores: ['heads', 'blocks'],
        async run(tx) {
          const heads = tx.objectStore('heads')
          const row = await fetchRow(heads, id)
          // WebCrypto would close the transaction. Recheck the verified bytes under the lock.
          if (row?.token !== prior?.token) {
            if (!row || BigInt(row.token) <= BigInt(prior?.token ?? '0'))
              throw new Error('corrupt-head')
            return row
          }
          if (row && prior) {
            if (!equal(row.head, prior.head)) return row
            if (row.witnesses.some((v, i) => v !== prior.witnesses[i]))
              throw new Error('corrupt-head')
          }
          await insert(tx, { blocks, id })
          heads.put({ head, token, witnesses }, id)
          return null
        },
      })
      if (!winner) return { status: 'stored', token }
      if ((await hash(winner.head)) !== winner.witnesses[0]) throw new Error('corrupt-head')
      if (winner.token === expected) return { status: 'conflict' }
      return classify(winner, { digest, expected })
    },
    key,
    async load(id) {
      const row = await load(db, id)
      if (!row) return null
      return { head: row.head, token: row.token }
    },
    async readBlock(options) {
      const { id } = options
      if (!validId(id)) throw new TypeError('invalid-id')
      const digest = hex(copy(options.digest, 32))
      const data = await transaction(db, {
        mode: 'readonly',
        stores: ['blocks'],
        run: (tx) => lookup(tx.objectStore('blocks'), [id, digest]),
      })
      if (!data) throw new Error('missing-block')
      if (
        !(data.value instanceof Uint8Array) ||
        data.value.length > 5 << 20 ||
        (await hash(data.value)) !== digest
      )
        throw new Error('corrupt-block')
      return data.value
    },
    async writeBlocks(options) {
      const { id } = options
      const blocks = await prepare(options)
      return transaction(db, {
        mode: 'readwrite',
        stores: ['blocks'],
        run: (tx) => insert(tx, { blocks, id }),
      })
    },
  }
}

/** Host contracts that require no browser declarations. */
export declare namespace indexedDb {
  /** One tenant in the current origin and storage partition. */
  type Options = {
    /** Supply 32 random bytes. Keep them outside IndexedDB. */
    key: Uint8Array
    /** Stable database name. */
    name: string
  }
  /** A connection to the tenant's database. */
  type Store = {
    /** Stop new transactions without deleting records. */
    close(): void
    /** Install blocks and head together, or consult the last two winning transitions. */
    compareExchangeHead(options: Proposal): Promise<Exchange>
    /** Private copy of the host key. */
    readonly key: Uint8Array
    /** Read an owned head and token, or null for absence. */
    load(id: string): Promise<Head | null>
    /** Verify the raw SHA-256 digest before returning owned bytes. */
    readBlock(options: { digest: Uint8Array; id: string }): Promise<Uint8Array>
    /** Verify and stage immutable blocks by instance and raw SHA-256 digest. */
    writeBlocks(options: Batch): Promise<void>
  }
}

function openDatabase(name: string) {
  return new Promise<IDBDatabase>((resolve, reject) => {
    const request = indexedDB.open(name, 1)
    request.onupgradeneeded = () => {
      request.result.createObjectStore('blocks')
      request.result.createObjectStore('heads')
    }
    request.onerror = () => reject(request.error)
    request.onsuccess = () => resolve(request.result)
  })
}

function validId(id: string) {
  return (
    typeof id === 'string' &&
    id.length > 0 &&
    id.length <= 255 &&
    !id.includes('\0') &&
    id.isWellFormed() &&
    new TextEncoder().encode(id).length <= 255
  )
}

async function load(db: IDBDatabase, id: string) {
  if (!validId(id)) throw new TypeError('invalid-id')
  const row = await transaction(db, {
    mode: 'readonly',
    stores: ['heads'],
    run: (tx) => fetchRow(tx.objectStore('heads'), id),
  })
  if (row && (await hash(row.head)) !== row.witnesses[0]) throw new Error('corrupt-head')
  return row
}

function equal(a: Uint8Array, b: Uint8Array) {
  return a.length === b.length && a.every((byte, index) => byte === b[index])
}

function copy(bytes: Uint8Array, size?: number) {
  if (!(bytes instanceof Uint8Array) || (size !== undefined && bytes.length !== size))
    throw new TypeError('invalid-bytes')
  return new Uint8Array(bytes)
}

function hex(bytes: Uint8Array) {
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join('')
}

async function hash(bytes: Uint8Array) {
  if (!(bytes.buffer instanceof ArrayBuffer)) throw new TypeError('invalid-buffer')
  const source = new Uint8Array(bytes.buffer, bytes.byteOffset, bytes.byteLength)
  return hex(new Uint8Array(await crypto.subtle.digest('SHA-256', source)))
}

async function prepare(options: Batch) {
  if (!validId(options.id)) throw new TypeError('invalid-id')
  if (options.blocks.length > 256) throw new RangeError('batch-limit')
  const blocks = await Promise.all(
    options.blocks.map(async (block) => {
      if (block.data.length > 5 << 20) throw new RangeError('block-limit')
      const data = copy(block.data)
      const digest = hex(copy(block.digest, 32))
      if ((await hash(data)) !== digest) throw new Error('corrupt-block')
      return [digest, data] as const
    }),
  )
  return new Map(blocks)
}

const maxToken = 0xffff_ffff_ffff_ffffn

function validToken(token: unknown): token is string {
  return typeof token === 'string' && /^[1-9][0-9]{0,19}$/.test(token) && BigInt(token) <= maxToken
}

async function fetchRow(store: IDBObjectStore, id: string): Promise<Row | null> {
  const record = await lookup(store, id)
  if (!record) return null
  const row = record.value as Partial<Row> | null
  if (
    !row ||
    !validToken(row.token) ||
    !(row.head instanceof Uint8Array) ||
    row.head.length > 4096 ||
    !Array.isArray(row.witnesses) ||
    row.witnesses.length !== (row.token === '1' ? 1 : 2)
  )
    throw new Error('corrupt-head')
  for (const digest of row.witnesses) {
    if (typeof digest !== 'string' || !/^[0-9a-f]{64}$/.test(digest))
      throw new Error('corrupt-head')
  }
  return { head: row.head, token: row.token, witnesses: row.witnesses }
}

// Consecutive tokens identify the two predecessors without a separate witness table.
function classify(
  row: Row | null,
  options: { digest: string; expected: string | null },
): Exclude<Exchange, { status: 'stored' }> {
  const { digest, expected } = options
  const current = BigInt(row?.token ?? '0')
  const distance = current - BigInt(expected ?? '0')
  if (distance < 1n || distance > 2n) return { status: 'uncertain' }
  const winner = row?.witnesses[Number(distance - 1n)]
  return { status: winner === digest ? 'replayed' : 'conflict' }
}

function lookup(store: IDBObjectStore, key: IDBValidKey) {
  return new Promise<{ value: unknown } | null>((resolve, reject) => {
    const request = store.openCursor(key)
    request.onerror = () => reject(request.error)
    request.onsuccess = () => resolve(request.result)
  })
}

async function insert(
  tx: IDBTransaction,
  options: { blocks: ReadonlyMap<string, Uint8Array>; id: string },
) {
  const store = tx.objectStore('blocks')
  await Promise.all(
    Array.from(options.blocks, async (entry) => {
      const [digest, data] = entry
      const key = [options.id, digest]
      const existing = await lookup(store, key)
      if (!existing) {
        store.add(data, key)
        return
      }
      const old = existing.value
      if (!(old instanceof Uint8Array) || !equal(old, data)) throw new Error('corrupt-block')
    }),
  )
}

// Await only IndexedDB requests inside run. A later task cannot extend the transaction.
function transaction<T>(
  db: IDBDatabase,
  options: {
    mode: 'readonly' | 'readwrite'
    run(tx: IDBTransaction): Promise<T>
    stores: string[]
  },
) {
  return new Promise<T>((resolve, reject) => {
    const tx = db.transaction(options.stores, options.mode, { durability: 'strict' })
    const result = options.run(tx)
    tx.oncomplete = () => resolve(result)
    tx.onabort = () => reject(tx.error ?? new DOMException('aborted', 'AbortError'))
    result.catch((error: unknown) => {
      tx.onabort = () => reject(error)
      if (!tx.error) tx.abort()
    })
  })
}
