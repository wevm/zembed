/**
 * Drives the core's external store (src/abi/external.zig) on an asynchronous `Store`. The host
 * feeds the heads the core names before each core call, and each head or block a refused read
 * names before the retry. It sends the outbox after the call, before any event, work item or
 * result leaves it. A refused proposal fences the cache.
 * @module
 */
import type { Block, Store } from '../Sandbox.js'
import { HostError } from '../Sandbox.js'
import * as Abi from './Abi.js'
import type * as Core from './Core.js'
import * as Failure from './Failure.js'

/** One sandbox's store driver. */
export type Driver = ReturnType<typeof open>

/** Opens the core's cache for `store` in `core`. */
export function open(core: Core.Instance, store: Store) {
  if (!(store.key instanceof Uint8Array) || store.key.length !== 32)
    throw new HostError('unsupported')
  const { exports } = core
  const opened = core.handle((out) =>
    core.with([store.key], (key) => exports.zembed_store_external(key + 8, out)),
  )
  if (opened.status) throw Failure.of(opened.status)
  const raw = opened.handle
  // Core tokens of each id, by store token. Fed heads take numbers above 2^40.
  const tokens = new Map<string, { numbers: Map<string, bigint>; texts: Map<bigint, string> }>()
  let fresh = 1n << 40n
  let tail: Promise<unknown> = Promise.resolve()
  let pending = 0
  let failure: HostError | undefined
  let fenced = false

  // Surface a deferred publication error once, then refuse further work on this cache.
  function check() {
    if (failure) {
      const error = failure
      failure = undefined
      throw error
    }
    if (fenced) throw new HostError('ownership-lost')
  }

  function table(id: string) {
    let entry = tokens.get(id)
    if (!entry) tokens.set(id, (entry = { numbers: new Map(), texts: new Map() }))
    return entry
  }
  function bind(id: string, number: bigint, text: string) {
    const entry = table(id)
    entry.numbers.set(text, number)
    entry.texts.set(number, text)
  }

  /** Feeds the store's current head of each id. */
  async function refresh(...ids: readonly string[]) {
    for (const id of ids) {
      const head = await read(() => store.load(id))
      // The core refuses a head past its bound as corrupt.
      if (
        head !== null &&
        (!head ||
          typeof head.token !== 'string' ||
          !head.token ||
          !(head.head instanceof Uint8Array))
      )
        throw new HostError('corrupt')
      const status = (() => {
        if (!head) return core.with([id], (name) => exports.zembed_store_head(raw, name, 0n, 0))
        let number = table(id).numbers.get(head.token)
        if (number === undefined) bind(id, (number = fresh++), head.token)
        return core.with([id, head.head], (name, bytes) =>
          exports.zembed_store_head(raw, name, number, bytes),
        )
      })()
      if (status) throw Failure.of(status)
    }
  }

  /**
   * Feeds each head and block the last refused reads named (`zembed_store_missing`). Returns
   * false without a miss. A block of another digest leaves its miss in place, so it is corrupt.
   */
  async function fill() {
    const misses = missing()
    for (const miss of misses) {
      if (!miss.digest) {
        await refresh(miss.id)
        continue
      }
      const { digest, id } = miss
      const block = await read(() => store.readBlock({ digest, id }))
      if (!(block instanceof Uint8Array)) throw new HostError('corrupt')
      feed(block)
    }
    const left = missing()
    if (left.some((miss) => misses.some((was) => same(was, miss)))) throw new HostError('corrupt')
    return misses.length > 0
  }

  // Each miss: a kind byte (0 for a block, 1 for a head), a block's digest, the id's length
  // as a little-endian u32, then the id.
  function missing() {
    const { bytes } = core.buffer((out) => exports.zembed_store_missing(raw, out))
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    const misses: { digest?: Uint8Array; id: string }[] = []
    let at = 0
    while (at < bytes.length) {
      const block = bytes[at++] === 0
      const digest = block ? bytes.slice(at, (at += 32)) : undefined
      const length = view.getUint32(at, true)
      const id = new TextDecoder().decode(bytes.subarray(at + 4, (at += 4 + length)))
      misses.push(digest ? { digest, id } : { id })
    }
    return misses
  }

  // The core refuses a block past its bound as corrupt.
  function feed(block: Uint8Array) {
    const status = core.with([block], (data) => exports.zembed_store_block(raw, data))
    if (status) throw Failure.of(status)
  }

  function outbox() {
    const { bytes, status } = core.buffer((out) => exports.zembed_store_outbox(raw, out))
    if (status) throw Failure.of(status)
    return bytes
  }

  // Detach each proposal before yielding to another synchronous step.
  function defer() {
    const bytes = outbox()
    if (!bytes.length) return
    let committed = false
    pending++
    tail = tail.then(async () => {
      try {
        if (fenced) return
        await flush(bytes)
        committed = true
      } catch (error) {
        failure = error instanceof HostError ? error : new HostError('storage')
      } finally {
        pending--
      }
    })
    // A report belongs to this publication. Later writes cannot invalidate it.
    return () => {
      if (!committed) throw new HostError(fenced ? 'ownership-lost' : 'busy')
    }
  }

  /** Sends the outbox in order. A refused proposal fences the cache and throws. */
  async function flush(bytes = outbox()) {
    try {
      await publish(bytes)
    } catch (error) {
      fenced = true
      exports.zembed_store_fence(raw)
      throw error
    }
  }

  async function publish(bytes: Uint8Array) {
    const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
    let at = 0
    const u32 = () => ((at += 4), view.getUint32(at - 4, true))
    const take = (length: number) => bytes.slice(at, (at += length))
    while (at < bytes.length) {
      const kind = bytes[at++]
      const id = new TextDecoder().decode(take(u32()))
      const blocks: Block[] = []
      for (let count = u32(); count > 0; count--) {
        const digest = take(32)
        blocks.push({ data: take(u32()), digest })
      }
      if (kind === 0) {
        await read(() => store.writeBlocks({ blocks, id }))
        continue
      }
      const expected = view.getBigUint64(at, true)
      const local = view.getBigUint64(at + 8, true)
      at += 16
      const head = take(u32())
      await exchange({ blocks, expected, head, id, local })
    }
  }

  async function exchange(options: {
    blocks: Block[]
    expected: bigint
    head: Uint8Array
    id: string
    local: bigint
  }) {
    const { blocks, expected, head, id, local } = options
    const parent = expected === 0n ? null : table(id).texts.get(expected)
    const { storeOutcomes } = Abi
    // The core names the refusal of each answer. A new token must differ from its parent.
    const [outcome, token] = await (async (): Promise<readonly [number, string?]> => {
      if (parent === undefined) return [storeOutcomes.unknown]
      const result = await store.compareExchange({ blocks, expected: parent, head, id })
      if (result.status === 'conflict') return [storeOutcomes.conflict]
      if (result.status === 'replayed') return [storeOutcomes.replayed]
      if (result.status !== 'stored') return [storeOutcomes.unknown]
      if (typeof result.token !== 'string' || !result.token || result.token === parent)
        return [storeOutcomes.unknown]
      return [storeOutcomes.stored, result.token]
    })().catch((error: unknown) => {
      if (error instanceof HostError) throw error
      return [storeOutcomes.unknown] as const
    })
    const status = exports.zembed_store_exchanged(raw, expected, outcome)
    if (status) throw Failure.of(status)
    bind(id, local, token!)
  }

  return {
    defer,
    fill,
    /** The store IDs whose heads the core checks before each call of the sandbox `handle`. */
    heads(handle: number) {
      const { bytes } = core.buffer((out) => exports.zembed_store_heads(handle, out))
      const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength)
      const ids: string[] = []
      for (let at = 0; at < bytes.length;) {
        const length = view.getUint32(at, true)
        ids.push(new TextDecoder().decode(bytes.subarray(at + 4, (at += 4 + length))))
      }
      return ids
    },
    flush,
    raw,
    refresh,
    /** A synchronous snapshot cannot wait for a publication. */
    ready() {
      check()
      if (pending) throw new HostError('busy')
    },
    /** Runs store work one call at a time, after earlier publications. */
    serial<T>(run: () => Promise<T>): Promise<T> {
      pending++
      const result = tail.then(() => {
        check()
        return run()
      })
      const finish = () => {
        pending--
      }
      tail = result.then(finish, finish)
      return result
    },
    /** Waits for queued work before the instance goes. */
    async close() {
      await tail
      if (failure) throw failure
    },
  }
}

function same(a: { digest?: Uint8Array; id: string }, b: { digest?: Uint8Array; id: string }) {
  if (!a.digest || !b.digest) return !a.digest && !b.digest && a.id === b.id
  return a.digest.every((byte, i) => byte === b.digest![i])
}

async function read<T>(operation: () => Promise<T>) {
  try {
    return await operation()
  } catch (error) {
    if (error instanceof HostError) throw error
    throw new HostError('storage')
  }
}
