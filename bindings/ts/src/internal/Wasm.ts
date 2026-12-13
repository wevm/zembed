/**
 * Loads src/cell/wasm.zig with clocks and entropy, without filesystem access from wasm.
 * @module
 */
import type * as Fs from 'node:fs/promises'
import type { create as runtime } from '../Runtime.js'

type Start = (cell: number, context: number, size: number, source: number, len: number) => number

/** Exports of one reactor. */
export type Exports = {
  _initialize(): void
  memory: WebAssembly.Memory
  zcc_allocate(len: number): number
  zcc_close(cell: number): void
  zcc_free(ptr: number, len: number): void
  zcc_open_sliced(memory: number, checks: bigint, slice: bigint): number
  zcc_proceed(cell: number): number
  zcc_report(cell: number): number
  zcc_report_len(cell: number): number
  zcc_resolve(cell: number, id: number, ptr: number, len: number, failed: number): number
  zcc_snapshot(cell: number): bigint
  zcc_start: Start
  zcc_start_ts?: Start
  zcc_thaw(memory: number, checks: bigint, ptr: number, len: number): number
  zcc_waiting(cell: number): number
}

async function compile(typed = false) {
  const url = typed
    ? new URL(/* @vite-ignore */ './zembed-cell-ts.wasm', import.meta.url)
    : new URL(/* @vite-ignore */ './zembed-cell.wasm', import.meta.url)
  const fs = (
    globalThis as { process?: { getBuiltinModule?: (name: string) => unknown } }
  ).process?.getBuiltinModule?.('node:fs/promises') as typeof Fs | undefined
  if (fs && url.protocol === 'file:') return WebAssembly.compile(await fs.readFile(url))

  const response = await fetch(url)
  if (!response.ok) throw new Error(`Cannot load ${url.pathname}: ${response.status}`)
  return WebAssembly.compile(await response.arrayBuffer())
}

/** Instantiate one WASI reactor per runtime. */
export async function load(options: runtime.Options): Promise<Exports> {
  const module = options.module ?? (await compile(options.typescript))
  let memory: WebAssembly.Memory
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
  const instance = await WebAssembly.instantiate(module, { wasi_snapshot_preview1: wasi })
  const wasm = instance.exports as unknown as Exports
  memory = wasm.memory
  wasm._initialize()
  if (options.typescript && !wasm.zcc_start_ts)
    throw new TypeError('Expected the TypeScript module.')
  return wasm
}
