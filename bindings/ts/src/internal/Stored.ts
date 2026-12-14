/** Drive the portable volume codec. Never retain a Wasm byte view across a store call. @module */
import type { Files } from '../Files.js'
import { HostError } from '../Os.js'
import type { Block, Store } from '../Os.js'

type Exports = {
  memory: WebAssembly.Memory
  zfs_accept(handle: number): void
  zfs_begin(...args: number[]): number
  zfs_feed(handle: number): number
  zfs_input(handle: number, size: number): number
  zfs_inspect(handle: number, index: number): number
}

/** One owner serializes all views. A failed proposal fences the cache in Zig. */
export type Driver = {
  /** Stable incarnation prefix for serialized file observations. */
  binding: string
  /** Drain admitted calls before releasing the Wasm instance. */
  close(): Promise<void>
  /** Install the proposal, if any. */
  publish(): Promise<void>
  /** Serialize owner calls with file operations. Pass only clonable inputs. */
  run<T, U>(action: (input: T) => U | Promise<U>, input: T): Promise<U>
  /** Copy each caller's inputs before admission. */
  wrap(files: Files): Files
}

function check(code: number, errors: open.Options['errors']) {
  if (code) throw new HostError(errors[code] ?? 'unsupported')
}

async function read<T>(operation: () => Promise<T>) {
  try {
    return await operation()
  } catch (error) {
    if (error instanceof HostError) throw error
    throw new HostError('storage')
  }
}

/** Attach after seeding, before the first view escapes. */
export async function open(
  exports: WebAssembly.Exports | object,
  options: open.Options,
): Promise<Driver> {
  const { access, claim, errors, handle, id, store } = options
  const wasm = exports as Exports
  if (
    !wasm.zfs_begin ||
    typeof store.compareExchangeHead !== 'function' ||
    typeof id !== 'string' ||
    !id ||
    id.length > 255 ||
    !id.isWellFormed() ||
    id.includes('\0')
  )
    throw new HostError('unsupported')
  const name = new TextEncoder().encode(id)
  if (name.length > 255 || !(store.key instanceof Uint8Array) || store.key.length !== 32)
    throw new HostError('unsupported')
  const key = new Uint8Array(store.key)
  const initial = await read(() => store.load(id))
  if (
    initial !== null &&
    (!initial ||
      typeof initial.token !== 'string' ||
      !initial.token ||
      !(initial.head instanceof Uint8Array) ||
      initial.head.length > 4096)
  )
    throw new HostError('corrupt')
  if (claim && !initial) throw new HostError('not-found')
  if (!claim && initial) throw new HostError('already-exists')
  const { cwd, read: readable, write } = access
  function upload(parts: readonly Uint8Array[]) {
    const len = parts.reduce((n, part) => n + part.length, 0)
    const ptr = wasm.zfs_input(handle, len) >>> 0
    if (!ptr) throw new HostError('limit')
    const slab = new Uint8Array(wasm.memory.buffer, ptr, len)
    let offset = 0
    for (const part of parts) {
      slab.set(part, offset)
      offset += part.length
    }
  }
  upload([
    key,
    crypto.getRandomValues(new Uint8Array(16)),
    name,
    cwd,
    readable,
    write,
    initial?.head ?? new Uint8Array(),
  ])
  check(
    wasm.zfs_begin(handle, name.length, cwd.length, readable.length, write.length, Number(claim)),
    errors,
  )

  function inspect(index = 0xffffffff) {
    const ptr = wasm.zfs_inspect(handle, index) >>> 0
    const words = new Uint32Array(wasm.memory.buffer, ptr, 9)
    const take = (p: number, n: number) => new Uint8Array(words.buffer, p, n).slice()
    const need = words[0] === 1
    return {
      batch: words[2]!,
      count: words[3]!,
      data: take(words[7]!, words[5]!),
      digest: take(words[8]!, need || index !== 0xffffffff ? 32 : 16),
      need,
    }
  }

  let state = inspect()
  while (state.need) {
    const block = await read(() => store.readBlock({ digest: state.digest, id }))
    if (!(block instanceof Uint8Array) || block.length > 5 << 20) throw new HostError('corrupt')
    upload([block])
    check(wasm.zfs_feed(handle), errors)
    state = inspect()
  }
  return drive(
    { accept: () => wasm.zfs_accept(handle), inspect },
    { binding: state.digest.join('.') + ':', id, initial, store },
  )
}

/** Inputs already belong to the owner. */
export declare namespace open {
  /** The host supplies access policy and entropy, never a guest. */
  type Options = {
    access: { cwd: Uint8Array; read: Uint8Array; write: Uint8Array }
    claim: boolean
    errors: Readonly<Record<number, HostError['code']>>
    handle: number
    id: string
    store: Store
  }
}

type Codec = {
  accept(): void
  inspect(index?: number): Block & { batch: number; count: number }
}

function drive(
  codec: Codec | undefined,
  options: {
    binding: string
    id: string
    initial: Awaited<ReturnType<Store['load']>>
    store: Store
  },
): Driver {
  const { binding, id } = options
  let owner: Store | undefined = options.store
  let accepted = options.initial
  let tail = Promise.resolve()
  let closed = false

  async function publish() {
    const store = owner
    if (!codec || !store) throw new HostError('closed')
    const { batch, count, data: head } = codec.inspect()
    if (!head.length) return
    const blocks: Block[] = []
    for (let i = 0; i < count; i++) {
      if (blocks.length === batch)
        await read(() => store.writeBlocks({ blocks: blocks.splice(0), id }))
      const { data, digest } = codec.inspect(i)
      blocks.push({ data, digest })
    }
    try {
      const parent = accepted
        ? { expected: accepted.token, expectedHead: accepted.head }
        : { expected: null, expectedHead: null }
      const result = await store.compareExchangeHead({ blocks, ...parent, head, id })
      if (result.status === 'conflict' || result.status === 'replayed')
        throw new HostError(accepted ? 'ownership-lost' : 'already-exists')
      if (
        result.status !== 'stored' ||
        typeof result.token !== 'string' ||
        !result.token ||
        result.token === accepted?.token
      )
        throw new HostError('uncertain')
      codec.accept()
      accepted = { head, token: result.token }
    } catch (error) {
      if (error instanceof HostError) throw error
      throw new HostError('uncertain')
    }
  }

  async function run<T, U>(action: (arg: T) => U | Promise<U>, arg: T) {
    const store = owner
    if (closed || !store) throw new HostError('closed')
    const input = structuredClone(arg)
    // Structured clone preserves shared backing stores. Snapshot byte paths and data too.
    if (input && typeof input === 'object') {
      for (const [key, value] of Object.entries(input)) {
        if (value instanceof Uint8Array && !(value.buffer instanceof ArrayBuffer))
          Reflect.set(input, key, new Uint8Array(value))
      }
    }
    const result = tail.then(async () => {
      // Even a foreign review that skips Wasm must never publish a failed proposal.
      if (!codec || codec.inspect().data.length) throw new HostError('ownership-lost')
      const current = await read(() => store.load(id))
      // Deletion and recreation can reuse the numeric token, but not the authenticated head.
      if (
        !current ||
        !accepted ||
        current.token !== accepted.token ||
        current.head.length !== accepted.head.length ||
        !accepted.head.every((byte, i) => byte === current.head[i])
      )
        throw new HostError('ownership-lost')
      const reply = await action(input)
      await publish()
      return reply
    })
    // The caller receives the rejection. A refused read must not poison the queue.
    tail = result.then(
      () => {},
      () => {},
    )
    return result
  }
  return {
    binding,
    async close() {
      closed = true
      await tail
      owner = undefined
      codec = undefined
    },
    publish,
    run,
    wrap(fs) {
      return {
        appendFile: (input) => run(fs.appendFile, input),
        applyPatch: (input) => run(fs.applyPatch, input),
        edit: (input) => run(fs.edit, input),
        glob: (input) => run(fs.glob, input),
        grep: (input) => run(fs.grep, input),
        open: (input) => run(fs.open, input),
        readFile: (input) => run(fs.readFile, input),
        readText: (input) => run(fs.readText, input),
        rename: (input) => run(fs.rename, input),
        rm: (input) => run(fs.rm, input),
        writeFile: (input) => run(fs.writeFile, input),
        writeText: (input) => run(fs.writeText, input),
      }
    },
  }
}
