/**
 * Builds runtime images from trusted setup scripts and checks them before a sandbox runs one.
 * @module
 */
import type { CellOptions } from './Cell.js'
import * as Errors from './Errors.js'
import * as Core from './internal/Core.js'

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
  const { lib, memoryBytes, module, scripts } = options
  if (!Array.isArray(scripts) || scripts.some((script) => typeof script !== 'string'))
    throw new TypeError('Expected setup scripts.')
  const core = await instance({ ...(lib ? { lib } : {}), ...(module ? { module } : {}) })
  const { bytes, status } = core.with([JSON.stringify({ memoryBytes, scripts })], (text) =>
    core.buffer((out) => core.exports.zembed_images_build(text, out)),
  )
  // A failed setup returns its error's name and message. The core checks the heap's range.
  const name = Core.statusOf(status)
  if (name === 'failed') throw new Errors.HostError('image-setup', new TextDecoder().decode(bytes))
  if (name === 'limit' || name === 'invalid-json') throw new TypeError('Invalid memoryBytes.')
  if (status) throw new Errors.HostError('out-of-memory', 'Cannot build the image.')
  return bytes
}

// The module of a library without the shell, which carries the image builder and checker.
async function instance(options: {
  image?: Uint8Array
  lib?: CellOptions['lib']
  module?: WebAssembly.Module
}) {
  let lib = 0
  let intl = false
  for (const name of options.lib ?? []) {
    if (name === 'esnext.intl' || name === 'esnext.temporal') intl = true
    else lib = Math.max(lib, ['esnext', 'web', 'node'].indexOf(name))
  }
  if (options.image) {
    const recorded = Core.stamp(options.image)
    if (!recorded) throw new Errors.HostError('invalid-image', 'Invalid image.')
    ;({ intl, lib } = recorded)
  }
  const module = options.module ?? (await Core.compile({ intl, lib, python: false, shell: false }))
  return Core.instantiate(module, {})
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
  const core = await instance({ image, ...(module ? { module } : {}) })
  const status = core.with([image], (bytes) => core.exports.zembed_images_check(bytes))
  if (status) throw new Errors.HostError('invalid-image', 'The image does not match this module.')
}

/** Image validation options. */
export declare namespace validate {
  /** The module to check against. */
  type Options = {
    /** Precompiled bundled module. @default the bundled module for the image's library */
    module?: WebAssembly.Module
  }
}
