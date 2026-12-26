/**
 * Loads one runtime core module per runtime and calls its C ABI. A `Str` or `Buf` argument
 * crosses as the address of a pointer and length pair in the module's memory.
 * @module
 */
import type * as Fs from 'node:fs/promises'
import * as Abi from './Abi.js'

/** The module a runtime's options select. */
export type Selection = {
  /** Intl and Temporal. */
  readonly intl: boolean
  /** 0 for esnext, 1 for web and 2 for node. */
  readonly lib: number
  /** Python, in a module that also carries the shell. */
  readonly python: boolean
  /** The shell and its utilities. */
  readonly shell: boolean
}

/** The host callbacks a runtime serves. Each runs during a core call and must not throw. */
export type Host = {
  /** Answers a fs backend call with a `backend` code and the reply bytes. */
  readonly backend?: (op: number, path: string, arg: Uint8Array) => Backend
  /** Fills crypto bytes, or returns undefined on failure. */
  readonly bytes?: (length: number) => Uint8Array | undefined
  /** Reads the wall and monotonic clocks in milliseconds. */
  readonly clock?: { monotonic: () => number; wall: () => number }
  /** Draws a number in [0, 1). */
  readonly number?: () => number
  /**
   * Runs a synchronous action by its qualified name with JSON input. A failure without a reply
   * reads as `Tool failed`, which the core writes.
   */
  readonly sync?: (name: string, input: string) => { failed: boolean; reply?: string }
}

/** A backend reply. */
export type Backend = { code: number; reply?: Uint8Array }

/** The exports of one core module. */
export type Exports = {
  memory: WebAssembly.Memory
  zembed_alloc(len: number): number
  zembed_dealloc(ptr: number, len: number): void
  zembed_free(buf: number): void
  zembed_sink_reserve(sink: number, len: number): number
  zembed_wasm_open(
    options: number,
    files: number,
    context: number,
    flags: number,
    store: number,
    out: number,
  ): number
  zembed_store_external(key: number, out: number): number
  zembed_store_memory(out: number): number
  zembed_store_release(store: number): void
  zembed_store_head(store: number, id: number, token: bigint, bytes: number): number
  zembed_store_block(store: number, data: number): number
  zembed_store_missing(store: number, out: number): number
  zembed_store_heads(runtime: number, out: number): number
  zembed_store_prefetch(runtime: number): number
  zembed_store_outbox(store: number, out: number): number
  zembed_store_fence(store: number): void
  zembed_store_exchanged(store: number, expected: bigint, outcome: number): number
  zembed_runtime_capabilities(view: number, out: number): number
  zembed_runtime_refusal(view: number, out: number): number
  zembed_runtime_scope(view: number, options: number, out: number): number
  zembed_runtime_revoke(view: number): void
  zembed_runtime_close(view: number): void
  zembed_runtime_release(view: number): void
  zembed_runtime_declarations(view: number, out: number): number
  zembed_runtime_fs(view: number, action: number, input: number, out: number): number
  zembed_runtime_net(runtime: number, action: number, input: number, out: number): number
  zembed_runtime_fs_bytes(
    view: number,
    action: number,
    input: number,
    data: number,
    out: number,
  ): number
  zembed_wasm_fs_read(
    view: number,
    path: number,
    offset: bigint,
    length: number,
    out: number,
  ): number
  zembed_wasm_fs_write(view: number, mode: number, path: number, len: number, out: number): number
  zembed_runtime_fs_readdir(view: number, path: number, reserve: number, out: number): number
  zembed_runtime_fs_stat(view: number, path: number, follow: number, out: number): number
  zembed_runtime_fs_write(
    view: number,
    mode: number,
    path: number,
    data: number,
    out: number,
  ): number
  zembed_runtime_sh(view: number, source: number, out: number): number
  zembed_runtime_sh_inspect(view: number, source: number, options: number, out: number): number
  zembed_runtime_py(view: number, source: number, options: number, out: number): number
  zembed_runtime_exec(view: number, source: number, options: number, out: number): number
  zembed_runtime_invoke(view: number, name: number, input: number, out: number): number
  zembed_runtime_spawn(view: number, source: number, options: number, out: number): number
  zembed_runtime_restore(view: number, snapshot: number, options: number, out: number): number
  zembed_runtime_restore_checkpoint(
    view: number,
    language: number,
    checkpoint: number,
    replies: number,
    out: number,
  ): number
  zembed_session_create(view: number, options: number, out: number): number
  zembed_session_restore(view: number, snapshot: number, options: number, out: number): number
  zembed_session_exec(session: number, source: number, options: number, out: number): number
  zembed_session_spawn(session: number, source: number, options: number, out: number): number
  zembed_session_snapshot(session: number, out: number): number
  zembed_session_current(session: number, out: number): number
  zembed_session_release(session: number): void
  zembed_job_step(job: number, out: number): number
  zembed_job_settle(job: number, token: bigint, reply: number): number
  zembed_job_delta(job: number, out: number): number
  zembed_backend_answer(
    runtime: number,
    op: number,
    path: number,
    arg: number,
    code: number,
    reply: number,
  ): number
  zembed_live_claim(view: number, mount: number, out: number): number
  zembed_live_decide(flags: number, record: number): number
  zembed_live_execute(live: number, requests: number, out: number): number
  zembed_live_release(live: number): void
  zembed_job_resolve(job: number, id: number, value: number, now: number): number
  zembed_job_reject(job: number, id: number, message: number, now: number): number
  zembed_job_proceed(job: number): number
  zembed_job_checkpoint(job: number, out: number): number
  zembed_job_snapshot(job: number, out: number): number
  zembed_job_answers(job: number, out: number): number
  zembed_job_cancel(job: number): number
  zembed_session_close(session: number): number
  zembed_job_release(job: number): void
  zembed_images_build(scripts: number, out: number): number
  zembed_images_check(image: number): number
}

/** The kebab-case name of a status. */
export type Status = (typeof Abi.statuses)[number]

/** The name of a status code. */
export function statusOf(status: number): Status {
  return Abi.statuses[status] ?? 'other'
}

/** The file of the module a selection names. */
export function file(selection: Selection) {
  const lib = ['', '-web', '-node'][selection.lib]
  const interpreters = selection.python ? '-py' : selection.shell ? '-sh' : ''
  return `zembed-core${lib}${selection.intl ? '-intl' : ''}${interpreters}.wasm`
}

/** Fetches and compiles one packaged module, without importing Node APIs in a browser. */
// The one module-scope cache, a departure from the rule that keeps only constants at module
// scope. It holds at most one compiled module per file, eighteen in all, and no runtime state,
// so every runtime and `prefetch` share each download and compilation.
const compiled = new Map<string, Promise<WebAssembly.Module>>()

/** Compiles the module `selection` names once per process. A failed load is not kept. */
export function compile(selection: Selection) {
  const name = file(selection)
  const cached = compiled.get(name)
  if (cached) return cached
  const loading = load(name)
  compiled.set(name, loading)
  loading.catch(() => compiled.delete(name))
  return loading
}

async function load(name: string) {
  const url = new URL(/* @vite-ignore */ `./${name}`, import.meta.url)
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof Fs | undefined
  if (fs && url.protocol === 'file:') return WebAssembly.compile(await fs.readFile(url))
  const response = await fetch(url)
  if (!response.ok) throw new Error(`Cannot load ${url.pathname}: ${response.status}`)
  return WebAssembly.compile(await response.arrayBuffer())
}

/** The library a setup image's stamp records before its heap, or undefined for other bytes. */
export function stamp(image: Uint8Array) {
  const { imageHeapOffset, imageStampIntl, imageStampMagic, imageStampOffset } = Abi.bounds
  if (image.length < imageHeapOffset) return undefined
  const view = new DataView(image.buffer, image.byteOffset + imageHeapOffset - imageStampOffset, 8)
  if (view.getUint32(0, true) !== imageStampMagic) return undefined
  const word = view.getUint32(4, true)
  return { intl: (word & imageStampIntl) !== 0, lib: word & (imageStampIntl - 1) }
}

/** One instance: its exports and the helpers that lay out arguments in its memory. */
export type Instance = ReturnType<typeof bind>

/** Instantiates `module` with `host` as its only runtime's callbacks. */
export async function instantiate(module: WebAssembly.Module, host: Host) {
  let core: Instance | undefined
  const decoder = new TextDecoder()
  const text = (ptr: number, len: number) =>
    decoder.decode(new Uint8Array(core!.exports.memory.buffer, ptr >>> 0, len >>> 0))
  // The last reply of a synchronous action, which the core copies before the next call.
  let reply: [number, number] | undefined
  const seed = new BigUint64Array(1)
  const instance = await WebAssembly.instantiate(module, {
    env: {
      zembed_wall_ms: () => Date.now(),
      zembed_monotonic_ms: () => performance.now(),
      zembed_seed: () => crypto.getRandomValues(seed)[0]!,
    },
    zembed: {
      host_wall: () => safe(() => host.clock!.wall()),
      host_monotonic: () => safe(() => host.clock!.monotonic()),
      host_number: () => safe(() => host.number!()),
      host_bytes(_context: number, ptr: number, len: number) {
        try {
          const bytes = host.bytes!(len >>> 0)
          if (!(bytes instanceof Uint8Array) || bytes.length !== len >>> 0) return 0
          new Uint8Array(core!.exports.memory.buffer, ptr >>> 0, len >>> 0).set(bytes)
          return 1
        } catch {
          return 0
        }
      },
      host_sync(_context: number, name: number, input: number, out: number) {
        const words = new Uint32Array(core!.exports.memory.buffer)
        const result = host.sync!(
          text(words[name >>> 2]!, words[(name >>> 2) + 1]!),
          text(words[input >>> 2]!, words[(input >>> 2) + 1]!),
        )
        if (reply) core!.exports.zembed_dealloc(...reply)
        const bytes = new TextEncoder().encode(result.reply ?? '')
        const ptr = core!.alloc(bytes.length)
        reply = [ptr, bytes.length]
        new Uint8Array(core!.exports.memory.buffer, ptr, bytes.length).set(bytes)
        new Uint32Array(core!.exports.memory.buffer, out >>> 0, 2).set([ptr, bytes.length])
        if (!result.failed) return 0
        return result.reply === undefined ? 2 : 1
      },
      host_upload: (dest: number, start: number, len: number) =>
        core!.uploaded(dest >>> 0, start >>> 0, len >>> 0),
      host_backend(
        _context: number,
        op: number,
        path: number,
        pathLength: number,
        arg: number,
        argLength: number,
        sink: number,
      ) {
        const memory = () => core!.exports.memory.buffer
        const name = text(path, pathLength)
        const data = new Uint8Array(memory(), arg >>> 0, argLength >>> 0).slice()
        const answer = host.backend!(op, name, data)
        const bytes = answer.reply
        if (bytes?.length) {
          const at = core!.exports.zembed_sink_reserve(sink, bytes.length) >>> 0
          if (!at) return Abi.backendReplies.storage
          new Uint8Array(memory(), at, bytes.length).set(bytes)
        }
        return answer.code
      },
    },
  })
  core = bind(instance.exports as unknown as Exports)
  return core
}

// A throwing source reads as NaN, which the core treats as an unreadable clock.
function safe(read: () => number) {
  try {
    return read()
  } catch {
    return Number.NaN
  }
}

function bind(exports: Exports) {
  const encoder = new TextEncoder()
  function alloc(len: number) {
    const ptr = exports.zembed_alloc(len) >>> 0
    if (!ptr) throw new RangeError('The runtime core is out of memory.')
    return ptr
  }
  // Lays out each argument as a pointer and length pair followed by its bytes. A short string
  // encodes straight into its slot, which holds three bytes per UTF-16 unit, its UTF-8 bound. A
  // long one encodes first, so its slot takes only its own bytes from the heap.
  function strs(input: readonly (string | Uint8Array)[]) {
    const args = input.map((arg) =>
      typeof arg === 'string' && arg.length > 4096 ? encoder.encode(arg) : arg,
    )
    const room = (arg: string | Uint8Array) =>
      8 + (((typeof arg === 'string' ? arg.length * 3 : arg.length) + 7) & ~7)
    const size = args.reduce((total, arg) => total + room(arg), 0)
    const base = alloc(size)
    const view = new DataView(exports.memory.buffer)
    const bytes = new Uint8Array(exports.memory.buffer)
    const addresses: number[] = []
    let at = base
    for (const arg of args) {
      const length =
        typeof arg === 'string'
          ? encoder.encodeInto(arg, bytes.subarray(at + 8, at + 8 + arg.length * 3)).written
          : (bytes.set(arg, at + 8), arg.length)
      view.setUint32(at, at + 8, true)
      view.setUint32(at + 4, length, true)
      addresses.push(at)
      at += room(arg)
    }
    return { addresses, free: () => exports.zembed_dealloc(base, size) }
  }
  // One region serves every binary file call: its output, the largest being a commit, then
  // the path's pointer and length and its bytes. File calls never reenter the core.
  const output = 4128
  let region = 0
  let room = 0
  // The bytes an upload write copies from, set only during that call.
  let source: Uint8Array | undefined
  let memory = exports.memory.buffer
  let bytes = new Uint8Array(memory)
  let words = new DataView(memory)
  function views() {
    if (exports.memory.buffer === memory) return
    memory = exports.memory.buffer
    bytes = new Uint8Array(memory)
    words = new DataView(memory)
  }
  return {
    alloc,
    exports,
    /** The core's memory as bytes and as words, refreshed after growth. */
    memory() {
      views()
      return { bytes, words }
    },
    /**
     * Calls `run` with `path` laid out in the file region and the region's output address. A
     * path holds at most 4096 bytes, so the region grows only for a refused path.
     */
    path<T>(path: string | Uint8Array, run: (path: number, out: number) => T): T {
      const need = output + 8 + (typeof path === 'string' ? path.length * 3 : path.length)
      if (need > room) {
        if (room) exports.zembed_dealloc(region, room)
        room = 0
        region = alloc(Math.max(need, 8192))
        room = Math.max(need, 8192)
      }
      views()
      const at = region + output
      const length =
        typeof path === 'string'
          ? encoder.encodeInto(path, bytes.subarray(at + 8, region + room)).written
          : (bytes.set(path, at + 8), path.length)
      words.setUint32(at, at + 8, true)
      words.setUint32(at + 4, length, true)
      return run(at, region)
    },
    /** Runs `run` while the core's `host_upload` calls copy from `data`. */
    upload<T>(data: Uint8Array, run: () => T): T {
      source = data
      try {
        return run()
      } finally {
        source = undefined
      }
    },
    /** Copies `len` bytes of the current upload at `start` into the core's memory at `dest`. */
    uploaded(dest: number, start: number, len: number) {
      views()
      bytes.set(source!.subarray(start, start + len), dest)
    },
    /** Calls `run` with each argument's address, then frees them. */
    with<T>(args: readonly (string | Uint8Array)[], run: (...addresses: number[]) => T): T {
      const { addresses, free } = strs(args)
      try {
        return run(...addresses)
      } finally {
        free()
      }
    },
    /** Calls `run` with an output slot and returns its status and the handle it wrote. */
    handle(run: (out: number) => number) {
      const out = alloc(8)
      try {
        const status = run(out)
        return { handle: new Uint32Array(exports.memory.buffer, out, 1)[0]!, status }
      } finally {
        exports.zembed_dealloc(out, 8)
      }
    },
    /** Calls `run` with a result buffer and returns its status and a copy of its bytes. */
    buffer(run: (out: number) => number) {
      const out = alloc(8)
      new Uint32Array(exports.memory.buffer, out, 2).set([0, 0])
      try {
        const status = run(out)
        const [ptr, len] = new Uint32Array(exports.memory.buffer, out, 2)
        const bytes = ptr
          ? new Uint8Array(exports.memory.buffer, ptr, len).slice()
          : new Uint8Array()
        if (ptr) exports.zembed_free(out)
        return { bytes, status }
      } finally {
        exports.zembed_dealloc(out, 8)
      }
    },
  }
}
