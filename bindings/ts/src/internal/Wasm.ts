/**
 * Loads src/cell/wasm.zig with clocks and entropy, without filesystem access from wasm.
 * @module
 */
import type * as Fs from 'node:fs/promises'
import type { CellOptions, Json } from '../Cell.js'
import * as Errors from '../Errors.js'
import * as Policy from './Policy.js'

type Start = (cell: number, context: number, size: number, source: number, len: number) => number

/** Exports of one reactor. */
export type Exports = {
  _initialize(): void
  memory: WebAssembly.Memory
  zcc_allocate(len: number): number
  zcc_bind?(cell: number): void
  zcc_child(tree: number, memory: number, fuel: bigint): number
  zcc_clock(cell: number, on: number): void
  zcc_intl?(): number
  zcc_lib?(): number
  zcc_advance(cell: number, now: number): void
  zcc_close(cell: number): void
  zcc_deterministic(cell: number, seed: bigint, startedAt: number): number
  zcc_free(ptr: number, len: number): void
  zcc_image?(ptr: number, len: number): number
  zcc_image_build?(memory: number, ptr: number, len: number): bigint
  zcc_isolated(memory: number, fuel: bigint): number
  zcc_journal?(cell: number, on: number): void
  zcc_limit(cell: number): number
  zcc_open_sliced(memory: number, checks: bigint, slice: bigint): number
  zcc_proceed(cell: number): number
  zcc_release(tree: number): void
  zcc_report(cell: number): number
  zcc_report_len(cell: number): number
  zcc_resolve(cell: number, id: number, ptr: number, len: number, failed: number): number
  zcc_session_init(cell: number, context: number, len: number): number
  zcc_session_thaw(memory: number, checks: bigint, ptr: number, len: number): number
  zcc_share(cell: number): number
  zcc_snapshot(cell: number): bigint
  zcc_start: Start
  zcc_start_ts?: Start
  zcc_thaw(memory: number, checks: bigint, ptr: number, len: number): number
  zcc_tree(memory: number, fuel: bigint): number
  zcc_turn(
    cell: number,
    source: number,
    len: number,
    typed: number,
    checks: bigint,
    slice: bigint,
    grants: number,
    grantsLength: number,
  ): number
  zcc_waiting(cell: number): number
}

/** Read one packaged tool image without importing Node APIs in a browser. */
export async function compile(name: string) {
  const url = new URL(/* @vite-ignore */ name, import.meta.url)
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof Fs | undefined
  if (fs && url.protocol === 'file:') return WebAssembly.compile(await fs.readFile(url))

  const response = await fetch(url)
  if (!response.ok) throw new Error(`Cannot load ${url.pathname}: ${response.status}`)
  return WebAssembly.compile(await response.arrayBuffer())
}

/** The library a runtime image records 24 bytes before its heap, or undefined for other bytes. */
export function stamp(image: Uint8Array) {
  if (image.length < 16384) return undefined
  const view = new DataView(image.buffer, image.byteOffset + 16384 - 24, 8)
  if (view.getUint32(0, true) !== 0x7a6a7369) return undefined
  const word = view.getUint32(4, true)
  return { intl: (word & 4) !== 0, lib: word & 3 }
}

/** A deterministic cell's hooks, which record and replay what its run reads from the host. */
export type Hook = {
  /** Return the clock reading for one `Date` or `performance.now()` read. `read` reads the host. */
  clock: (read: () => number) => number
  /**
   * Answer one synchronous tool request in place of the policy. `run` dispatches the request to
   * the policy's tool and returns its reply.
   */
  tool: (input: unknown, run: () => Json) => Json
}

/** Instantiate one WASI reactor per sandbox. */
export async function load(
  options: CellOptions & Pick<Policy.Defaults, 'clock' | 'random'>,
  cells: {
    /** Each deterministic cell's hooks for its synchronous tool requests and clock reads. */
    hooks?: Map<number, Hook>
    /** Each cell's host policy for its synchronous library requests. */
    policies: Map<number, Policy.Bound>
  },
): Promise<Exports> {
  const { hooks, policies } = cells
  let lib = 0
  let intl = false
  for (const name of options.lib ?? []) {
    // Intl and Temporal share one image, in the tsconfig names of their declarations.
    if (name === 'esnext.intl' || name === 'esnext.temporal') intl = true
    else {
      const index = ['esnext', 'web', 'node'].indexOf(name)
      if (index < 0) throw new TypeError('Unknown library.')
      lib = Math.max(index, lib)
    }
  }
  // A runtime image selects the module that holds the realm it grew from.
  if (options.image) {
    const recorded = stamp(options.image)
    if (!recorded) throw new Errors.HostError('invalid-image', 'Invalid image.')
    if (options.lib && (lib !== recorded.lib || (intl && !recorded.intl)))
      throw new TypeError('Library mismatch.')
    ;({ intl, lib } = recorded)
  }
  const suffix = ['', '-web', '-node'][lib]
  // Each Intl image ships with both parsers. A sandbox without it never fetches the file.
  const syntax = intl ? '-intl-ts' : options.typescript ? '-ts' : ''
  const module = options.module ?? (await compile(`./zembed-cell${suffix}${syntax}.wasm`))
  let memory: WebAssembly.Memory
  const encoder = new TextEncoder()
  const decoder = new TextDecoder()
  function sync(cell: number, ptr: number, len: number, out: number, capacity: number) {
    const policy = policies.get(cell >>> 0)
    if (!policy) return 0
    try {
      const json = decoder.decode(new Uint8Array(memory.buffer, ptr >>> 0, len))
      const request: unknown = JSON.parse(json)
      const run = () => Policy.dispatch(policy, request)
      // A deterministic cell records and replays its tool requests. Files and bytes pass by.
      const hook = hooks?.get(cell >>> 0)
      const tool = hook && Array.isArray(request) && request[0] === 'tool'
      const reply = JSON.stringify(tool ? hook.tool(request[1], run) : run())
      if (!reply || reply.length > capacity) return 0
      const bytes = new Uint8Array(memory.buffer, out >>> 0, capacity)
      const { read, written } = encoder.encodeInto(reply, bytes)
      return read === reply.length ? written : 0
    } catch {
      // Do not expose provider exceptions to the guest.
      return 0
    }
  }
  // A throwing source reads as zero in the engine, never as a guest exception.
  function journal(cell: number, kind: number) {
    try {
      const wall = () => (options.clock ? options.clock.wall() : Date.now())
      // A deterministic cell records or replays each clock read. Without a hook it reads zero.
      if (kind === 3) return hooks?.get(cell >>> 0)?.clock(wall) ?? 0
      if (kind === 0) return wall()
      if (kind === 1) return options.clock ? options.clock.monotonic() : performance.now()
      if (options.random?.number) return options.random.number()
      const bytes = options.random?.bytes(8) ?? crypto.getRandomValues(new Uint8Array(8))
      const view = new DataView(bytes.buffer, bytes.byteOffset, 8)
      const [high, low] = [view.getUint32(0, true), view.getUint32(4, true)]
      return ((high >>> 5) * 67108864 + (low >>> 6)) / 9007199254740992
    } catch {
      return Number.NaN
    }
  }
  const wasi = {
    clock_time_get(id: number, _precision: bigint, out: number) {
      const now = id === 0 ? Date.now() : performance.now()
      new DataView(memory.buffer).setBigUint64(out >>> 0, BigInt(Math.floor(now * 1e6)), true)
      return 0
    },
    // No descriptors except the diagnostic sink. WASI returns EBADF for all others.
    fd_close: () => 8,
    fd_fdstat_get: () => 8,
    fd_seek: () => 8,
    fd_write(_fd: number, iovs: number, count: number, out: number) {
      const view = new DataView(memory.buffer)
      let written = 0
      for (let i = 0; i < count; i++) written += view.getUint32((iovs >>> 0) + 8 * i + 4, true)
      view.setUint32(out >>> 0, written, true)
      return 0
    },
    random_get(buf: number, len: number) {
      for (let at = 0; at < len; at += 65536) {
        crypto.getRandomValues(
          new Uint8Array(memory.buffer, (buf >>> 0) + at, Math.min(65536, len - at)),
        )
      }
      return 0
    },
  }
  const instance = await WebAssembly.instantiate(module, {
    wasi_snapshot_preview1: wasi,
    zembed: { journal, sync },
  })
  const wasm = instance.exports as unknown as Exports
  memory = wasm.memory
  wasm._initialize()
  if (
    (options.lib || options.image) &&
    ((wasm.zcc_lib?.() ?? 0) !== lib || (intl && !wasm.zcc_intl?.()))
  )
    throw new TypeError('Library mismatch.')
  if (options.typescript && !wasm.zcc_start_ts)
    throw new TypeError('Expected the TypeScript module.')
  if (options.image) install(wasm, options.image)
  return wasm
}

// The instance keeps the copy for its lifetime. Every later cell restores it.
function install(wasm: Exports, image: Uint8Array) {
  const ptr = wasm.zcc_allocate(image.length)
  if (!ptr) throw new Errors.HostError('out-of-memory', 'Cannot copy the image.')
  new Uint8Array(wasm.memory.buffer, ptr, image.length).set(image)
  const status = wasm.zcc_image?.(ptr, image.length) ?? -1
  if (status === 0) return
  wasm.zcc_free(ptr, image.length)
  if (status === -2) throw new Errors.HostError('out-of-memory', 'Cannot check the image.')
  throw new Errors.HostError('invalid-image', 'The image does not match this module.')
}
