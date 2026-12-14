/** Register embedded programs without starting a cell. @module */
import { HostError } from '../Os.js'
import type { Tool } from '../Runtime.js'

/** A JavaScript image and the host tools its guests may call. */
export type JavaScript = {
  /** Interpreter namespace. */
  readonly name: 'js'
  /** Host handlers captured before any asynchronous work. */
  readonly tools: Readonly<Record<string, Tool>>
}

/**
 * Install the built-in JavaScript interpreter. Unsupported image options throw `Os.HostError`.
 * @example
 * ```ts
 * // Run without host tools.
 * import { Os } from 'zembed'
 * import { javascript } from 'zembed/programs'
 * const os = await Os.create({ programs: [javascript()] })
 * await os.close()
 * ```
 */
export function javascript(options: javascript.Options = {}): JavaScript {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some((key) => key !== 'tools') ||
    (options.tools !== undefined &&
      (!options.tools || typeof options.tools !== 'object' || Array.isArray(options.tools)))
  )
    throw new HostError('unsupported')
  return Object.freeze({ name: 'js', tools: Object.freeze({ ...options.tools }) })
}

/** Registration options. */
export declare namespace javascript {
  /** Named host calls. */
  type Options = {
    /** Expose these handlers to guest code. Each handler enforces its own policy. @default {} */
    tools?: Readonly<Record<string, Tool>>
  }
}
