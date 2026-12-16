/**
 * Renders tool declarations in zembed-declarations.wasm, the renderer of src/sdk/declarations.zig
 * that the Zig and Rust SDKs share. Each call instantiates the module and drops its memory.
 * @module
 */
import { HostError } from '../Sandbox.js'
import * as Wasm from './Wasm.js'

type Exports = {
  memory: WebAssembly.Memory
  zd_allocate(len: number): number
  zd_free(ptr: number, len: number): void
  zd_write(ptr: number, len: number): bigint
}

/** The grants `declarations.writeJson` reads, with each schema as JSON text. */
export type Document = {
  /** Declare `tools.fs`. */
  readonly fs: boolean
  /** Declare `tools.js`. */
  readonly js: boolean
  /** The hosts guest `fetch` reaches, or null without `net`. */
  readonly net: readonly string[] | null
  /** Custom tools in registration order. */
  readonly tools: readonly {
    /** Actions in registration order. */
    readonly actions: readonly {
      /** The doc comment above the action. */
      readonly description?: string | undefined
      /** The action's name. */
      readonly name: string
      /** The input's JSON Schema as JSON text. */
      readonly schema?: string | undefined
    }[]
    /** The tool's name. */
    readonly name: string
    /** Its actions return values instead of promises. */
    readonly sync: boolean
  }[]
}

/** Compile the packaged renderer. */
export function compile() {
  return Wasm.compile('./zembed-declarations.wasm')
}

/** Render `document` with the compiled renderer `module`. */
export async function write(module: WebAssembly.Module, document: Document) {
  const instance = await WebAssembly.instantiate(module, {})
  const exports = instance.exports as Exports
  const input = new TextEncoder().encode(JSON.stringify(document))
  const ptr = exports.zd_allocate(input.length)
  if (!ptr) throw new HostError('limit')
  new Uint8Array(exports.memory.buffer, ptr, input.length).set(input)
  const result = exports.zd_write(ptr, input.length)
  exports.zd_free(ptr, input.length)
  if (result === 0n) throw new HostError('limit')
  if (result === 1n) throw new HostError('unsupported')
  const at = Number(result & 0xffffffffn)
  const length = Number(result >> 32n)
  const text = new TextDecoder().decode(new Uint8Array(exports.memory.buffer, at, length))
  exports.zd_free(at, length)
  return text
}
