/** Register embedded programs without starting a cell. @module */
import { HostError } from '../Os.js'
import type { CellOptions, Tool } from '../Cell.js'
import type { Action, Context } from '../Command.js'

/** A trusted host callback, not a tool for guest code. */
export type Command = {
  /** Registered program name. */
  readonly name: string
  /** Return one action synchronously. Exceptions fail the job. */
  readonly run: (context: Context) => Action
}

/**
 * Register a command. Empty names and invalid callbacks throw `Os.HostError`.
 * @example
 * ```ts
 * // Exit without any host services.
 * import { Os } from 'zembed/lite'
 * import { command } from 'zembed/programs'
 *
 * await using os = await Os.create({
 *   programs: [command({ name: 'ok', run: () => ({ code: 0, type: 'exit' }) })],
 * })
 *
 * const result = await os.command.exec({ name: 'ok' })
 * console.log(result.status)
 * ```
 */
export function command(options: Command): Command {
  if (!options || Object.keys(options).some((key) => key !== 'name' && key !== 'run'))
    throw new HostError('unsupported')
  const { name, run } = options
  if (typeof name !== 'string' || !name || !name.isWellFormed() || typeof run !== 'function')
    throw new HostError('unsupported')
  return Object.freeze({ name, run })
}

/** The private filesystem requires no interpreter. */
export type Filesystem = {
  /** Optional precompiled zembed-fs.wasm, zembed-sh.wasm for sh or zembed-store.wasm for storage. */
  readonly module?: WebAssembly.Module
  /** Direct workspace namespace. */
  readonly name: 'fs'
}

/**
 * Expose private files to the harness. Guest code receives no new callbacks.
 * @example
 * ```ts
 * // Read back a private file.
 * import { Os } from 'zembed/lite'
 * import { fs } from 'zembed/programs'
 *
 * await using os = await Os.create({ programs: [fs()] })
 *
 * await os.fs.writeText({ path: 'log', text: 'ready' })
 * console.log((await os.fs.readText({ path: 'log' })).text)
 * ```
 */
export function fs(options: fs.Options = {}): Filesystem {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some((key) => key !== 'module')
  )
    throw new HostError('unsupported')
  return Object.freeze({ ...options, name: 'fs' })
}

/** Filesystem registration. */
export declare namespace fs {
  /** Supply a precompiled module instead of loading the bundled file. */
  type Options = Pick<Filesystem, 'module'>
}

/** A JavaScript image and the host tools its guests may call. */
export type JavaScript = {
  /** Image and policy for the owner's manual cells and sessions. */
  readonly cells: CellOptions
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
 *
 * await using os = await Os.create({ programs: [javascript()] })
 *
 * const result = await os.js.exec({ source: 'text(6 * 7)' })
 * console.log(result.output)
 * ```
 */
export function javascript(options: javascript.Options = {}): JavaScript {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some(
      (key) =>
        !['image', 'lib', 'limits', 'module', 'sandbox', 'tools', 'typescript'].includes(key),
    ) ||
    (options.tools !== undefined &&
      (!options.tools || typeof options.tools !== 'object' || Array.isArray(options.tools)))
  )
    throw new HostError('unsupported')
  const { tools, ...cells } = options
  return Object.freeze({ cells, name: 'js', tools: Object.freeze({ ...tools }) })
}

/** Registration options. */
export declare namespace javascript {
  /** Named host calls. */
  type Options = CellOptions & {
    /** Expose these handlers to guest code. Each handler enforces its own policy. @default {} */
    tools?: Readonly<Record<string, Tool>>
  }
}

/** An explicit HTTPS utility, never a host process. */
export type Network = {
  /** Route through the scheduler and the owner's HTTPS planner. */
  readonly kind: 'network'
  /** Command name and argument grammar. */
  readonly name: 'curl' | 'git' | 'wget'
}

/**
 * Register one utility. Execution requires a host, a network grant and a job identity.
 * @example
 * ```ts
 * // Register curl without granting network access.
 * import { Os } from 'zembed/lite'
 * import { network } from 'zembed/programs'
 *
 * await using os = await Os.create({ programs: [network('curl')] })
 *
 * console.log(os.capabilities.commands, os.capabilities.net.hosts)
 * ```
 */
export function network(name: Network['name']): Network {
  if (arguments.length !== 1 || !['curl', 'git', 'wget'].includes(name))
    throw new HostError('unsupported')
  return Object.freeze({ kind: 'network', name })
}

/** The standalone Python interpreter has no host callbacks. */
export type Python = {
  /** Optional precompiled zembed-python.wasm. */
  readonly module?: WebAssembly.Module
  /** Interpreter namespace. */
  readonly name: 'py'
}

/**
 * Install Python without granting host tools or host files. Invalid options throw `Os.HostError`.
 * @example
 * ```ts
 * // Run without a filesystem.
 * import { Os } from 'zembed/lite'
 * import { python } from 'zembed/programs'
 *
 * await using os = await Os.create({ programs: [python()] })
 *
 * const result = await os.py.exec({ source: 'print(6 * 7)' })
 * console.log(result.stdout.trim())
 * ```
 */
export function python(options: python.Options = {}): Python {
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some((key) => key !== 'module') ||
    (options.module !== undefined && !(options.module instanceof WebAssembly.Module))
  )
    throw new HostError('unsupported')
  return Object.freeze({ ...options, name: 'py' })
}

/** Python registration. */
export declare namespace python {
  /** Supply a precompiled module instead of loading the bundled file. */
  type Options = Pick<Python, 'module'>
}

/** Register the embedded shell and its utilities without any host callbacks. */
export type Shell = {
  /** Interpreter namespace. */
  readonly name: 'sh'
}

/**
 * Install the private shell and direct utilities in `capabilities.commands`.
 * Utilities share a private workspace even without `fs()`. Unsupported options throw `Os.HostError`.
 * @example
 * ```ts
 * // Pass shell output to a utility as bytes.
 * import { Os } from 'zembed/lite'
 * import { sh } from 'zembed/programs'
 *
 * await using os = await Os.create({ programs: [sh()] })
 *
 * const lines = await os.sh.exec({ source: 'echo b; echo a' })
 * const sorted = await os.command.exec({ name: 'sort', stdin: lines.stdout })
 *
 * console.log(new TextDecoder().decode(sorted.stdout).trimEnd())
 * ```
 */
export function sh(): Shell {
  if (arguments.length) throw new HostError('unsupported')
  return Object.freeze({ name: 'sh' })
}
