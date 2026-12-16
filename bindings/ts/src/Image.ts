/**
 * Builds runtime images from trusted setup scripts and checks them before a sandbox runs one.
 * @module
 */
import type { CellOptions } from './Cell.js'
import * as Errors from './Errors.js'
import * as Wasm from './internal/Wasm.js'

/**
 * Run trusted setup scripts once on a bundled realm and return the result as an image.
 * Each sandbox that registers `javascript({ image })` starts every cell from it. Setup must be
 * synchronous and deterministic: a clock read, a random draw, a queued job or more than 100
 * million units of fuel fails it with `Errors.HostError` code `image-setup`.
 * @example
 * ```ts
 * import { Image, Sandbox } from 'zembed'
 * import { javascript } from 'zembed/tools'
 *
 * const image = await Image.build({ scripts: ['globalThis.price = 21'] })
 * await using sandbox = await Sandbox.create({ tools: [javascript({ image })] })
 * await sandbox.js.exec('text(price * 2)')
 * ```
 */
export async function build(options: build.Options): Promise<Uint8Array> {
  const { lib, memoryBytes = 64 << 20, module, scripts } = options
  if (!Array.isArray(scripts) || scripts.some((script) => typeof script !== 'string'))
    throw new TypeError('Expected setup scripts.')
  if (!Number.isSafeInteger(memoryBytes) || memoryBytes < 2 << 20 || memoryBytes > 0xffffffff)
    throw new TypeError('Invalid memoryBytes.')
  const wasm = await Wasm.load(
    // Only modules with both parsers carry the builder. Their images restore in either.
    { ...(lib ? { lib } : {}), ...(module ? { module } : {}), typescript: true },
    { policies: new Map() },
  )
  if (!wasm.zcc_image_build) throw new Errors.HostError('invalid-image', 'No image builder.')
  const parts = scripts.map((script) => new TextEncoder().encode(script))
  const size = parts.reduce((total, part) => total + 4 + part.length, 0)
  const input = wasm.zcc_allocate(Math.max(size, 1))
  if (!input) throw new Errors.HostError('out-of-memory', 'Cannot copy the setup scripts.')
  let at = input
  for (const part of parts) {
    new DataView(wasm.memory.buffer).setUint32(at, part.length, true)
    new Uint8Array(wasm.memory.buffer, at + 4, part.length).set(part)
    at += 4 + part.length
  }
  const reply = wasm.zcc_image_build(memoryBytes, input, size)
  wasm.zcc_free(input, Math.max(size, 1))
  if (!reply) throw new Errors.HostError('out-of-memory', 'Cannot build the image.')

  const ptr = Number(BigInt.asUintN(32, reply))
  const len = Number(reply >> 32n)
  const bytes = new Uint8Array(wasm.memory.buffer, ptr, len).slice()
  wasm.zcc_free(ptr, len)
  if (!Wasm.stamp(bytes)) throw new Errors.HostError('image-setup', new TextDecoder().decode(bytes))
  return bytes
}

/** Image build options. */
export declare namespace build {
  /** Setup scripts and the realm they run on. */
  type Options = {
    /** The bundled library the image grows from. @default ['esnext'] */
    lib?: CellOptions['lib']
    /** Heap for the setup, which also bounds the image. @default 67108864 */
    memoryBytes?: number
    /** Precompiled bundled module with both parsers, for example in a Worker. */
    module?: WebAssembly.Module
    /** Trusted scripts in execution order. */
    scripts: readonly string[]
  }
}

/**
 * Check that `image` came from `build` on this package's module for its library. Throws
 * `Errors.HostError` code `invalid-image` for an image from another version, library or
 * module, or with damaged bytes. `Sandbox.create` runs the same check.
 * @example
 * ```ts
 * import { Image } from 'zembed'
 *
 * const image = await Image.build({ scripts: ['globalThis.price = 21'] })
 * await Image.validate(image)
 * ```
 */
export async function validate(image: Uint8Array, options: validate.Options = {}): Promise<void> {
  if (!(image instanceof Uint8Array)) throw new TypeError('Expected image bytes.')
  const { module } = options
  await Wasm.load({ image, ...(module ? { module } : {}) }, { policies: new Map() })
}

/** Image validation options. */
export declare namespace validate {
  /** The module to check against. */
  type Options = {
    /** Precompiled bundled module. @default the bundled module for the image's library */
    module?: WebAssembly.Module
  }
}
