/// <reference lib="esnext.disposable" preserve="true" />
/** Scope JavaScript runs, manual cells and sessions to one owner lifetime. @module */
import type { Cells, Output, Tool } from './Cell.js'
import * as Errors from './Errors.js'
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import * as Policy from './internal/Policy.js'
import type { JavaScript } from './programs/index.js'

/** Effective grants for this view. */
export type Capabilities = {
  /** Names of the host calls available to this view. */
  readonly hostTools: readonly string[]
  /** Interpreters this view can run. */
  readonly languages: readonly 'js'[]
}

/** One fresh JavaScript module. */
export type Exec = Scope & {
  /** Cancel before starting, between slices or during a tool wait. */
  signal?: AbortSignal
  /** Module source with optional top-level await. */
  source: string
}

/** Per-run ceilings. Scopes can only lower them. */
export type Limits = {
  /**
   * Positive fuel units, including prelude setup. Fresh runs take exact fuel.
   * Cells and sessions require at least 20,000 and round down to multiples of 10,000.
   * @default 10000000000
   */
  fuel?: number
  /** Guest heap in bytes, at least 2 MiB to fit all three built-in images. @default 67108864 */
  memoryBytes?: number
}

/** Only the owner can close the machine. */
export type Os = View & {
  /** Close the machine when an `await using` declaration leaves scope. */
  [Symbol.asyncDispose](): Promise<void>
  /** Stop active runs and invalidate all views. Safe to call again. */
  close(): Promise<void>
  /** Only the owner can drive manual cells or resume a trusted snapshot. */
  readonly js: View['js'] & Cells
}

/** Terminal receipt. No diagnostic text determines the status. */
export type Result = {
  /** Text and image chunks in emission order. */
  readonly output: readonly Output[]
} & (
  | { status: 'cancelled' }
  | { status: 'exited'; code: 0 }
  | { status: 'failed'; reason: 'guest' | 'permission-denied' }
  | { status: 'limited'; limit: 'fuel' | 'memoryBytes' | 'operations' | 'outputBytes' }
)

/** Restrictions on a view or an individual run. */
export type Scope = {
  /** Inherit omitted ceilings individually. */
  limits?: Limits
  /** Keep only these installed programs. Omit to inherit, or pass `[]` to disable all. */
  programs?: readonly 'js'[]
  /** Keep only these host tools. Omit to inherit, or pass `[]` to disable all. */
  tools?: readonly string[]
}

/** A view holds no owner operations. */
export type View = {
  /** Effective authority, independent of mutable caller input. */
  readonly capabilities: Capabilities
  /** Each call starts with fresh globals, zero clocks and the same non-secret random seed. */
  readonly js: {
    /** Reject invalid requests before dispatch. Guest failures return receipts. */
    exec(options: Exec): Promise<Result>
  }
  /** Return a narrower view or throw `HostError` on expansion. */
  scope(options: Scope): View
}

type Grants = { capabilities: Capabilities; limits: Required<Limits> }
type Machine = {
  controller: AbortController
  engine: Awaited<ReturnType<typeof Engine.create>> | undefined
  tools: Readonly<Record<string, Tool>>
}

function keys(input: object, allowed: readonly string[]) {
  if (
    !input ||
    typeof input !== 'object' ||
    Array.isArray(input) ||
    Object.keys(input).some((key) => !allowed.includes(key))
  )
    throw new HostError('unsupported')
}

function names<T extends string>(input: readonly T[], allowed: readonly T[]): readonly T[] {
  if (!Array.isArray(input)) throw new HostError('unsupported')
  const grant = [...input]
  if (
    grant.some((name) => typeof name !== 'string' || !name) ||
    new Set(grant).size !== grant.length
  )
    throw new HostError('unsupported')
  if (grant.some((name) => !allowed.includes(name))) throw new HostError('denied')
  return Object.freeze(grant)
}

function restrict(base: Grants, options: Scope): Grants {
  const { limits, programs, tools } = options
  let capabilities = base.capabilities
  if (programs !== undefined || tools !== undefined) {
    const { hostTools, languages } = capabilities
    capabilities = Object.freeze({
      hostTools: tools === undefined ? hostTools : names(tools, hostTools),
      languages: programs === undefined ? languages : names(programs, languages),
    })
  }
  if (limits === undefined) return { capabilities, limits: base.limits }
  keys(limits, ['fuel', 'memoryBytes'])
  const { fuel = base.limits.fuel, memoryBytes = base.limits.memoryBytes } = limits
  if (
    !Number.isSafeInteger(fuel) ||
    fuel <= 0 ||
    fuel > base.limits.fuel ||
    !Number.isSafeInteger(memoryBytes) ||
    memoryBytes < 2 << 20 ||
    memoryBytes > base.limits.memoryBytes
  )
    throw new HostError('limit')
  return { capabilities, limits: { fuel, memoryBytes } }
}

function view(machine: Machine, grants: Grants): View {
  return {
    capabilities: grants.capabilities,
    js: {
      exec: async (options) => {
        if (machine.controller.signal.aborted) throw new HostError('closed')
        keys(options, ['limits', 'programs', 'signal', 'source', 'tools'])
        if (typeof options.source !== 'string') throw new HostError('unsupported')
        return exec(machine, {
          ...restrict(grants, options),
          source: options.source,
          signal: options.signal,
        })
      },
    },
    scope(options) {
      if (machine.controller.signal.aborted) throw new HostError('closed')
      keys(options, ['limits', 'programs', 'tools'])
      return view(machine, restrict(grants, options))
    },
  }
}

async function exec(
  machine: Machine,
  options: Grants & { source: string; signal: AbortSignal | undefined },
): Promise<Result> {
  const { controller, engine, tools } = machine
  const { capabilities, limits, source } = options
  if (!engine || !capabilities.languages.includes('js')) throw new HostError('denied')
  const signal = options.signal
    ? AbortSignal.any([controller.signal, options.signal])
    : controller.signal
  let limit: Extract<Result, { status: 'limited' }>['limit'] | undefined
  function onLimit(value: NonNullable<typeof limit>) {
    limit = value
  }
  try {
    const { output, status } = await Driver.run(
      () => engine.isolated({ ...limits, onLimit, source }),
      {
        onEvent(event) {
          // Check the whole batch before the driver dispatches even its first call.
          if (
            event.type === 'timer' ||
            (event.type === 'tool' && !capabilities.hostTools.includes(event.name))
          )
            throw new HostError('denied')
        },
        onLimit,
        signal,
        source,
        tools,
      },
    )
    if (limit) return { limit, output, status: 'limited' }
    if (status === 'failed') return { output, reason: 'guest', status: 'failed' }
    return { code: 0, output, status: 'exited' }
  } catch (error) {
    if (signal.aborted) return { output: [], status: 'cancelled' }
    if (error instanceof HostError && error.code === 'denied')
      return { output: [], reason: 'permission-denied', status: 'failed' }
    if (error instanceof Errors.HostError && error.code === 'report-limit')
      return { limit: 'outputBytes', output: [], status: 'limited' }
    throw error
  }
}

/**
 * Install shipped programs. Explicit registrations replace their defaults.
 * Unsupported options and invalid limits throw `HostError` before execution.
 * @example
 * ```ts
 * // Give JavaScript one price lookup.
 * import { Os } from 'zembed'
 * import { javascript } from 'zembed/programs'
 *
 * await using os = await Os.create({
 *   programs: [javascript({ tools: { price: () => 21 } })],
 * })
 * await os.js.exec({ source: 'text(2 * await tools.price())' })
 * ```
 */
export function create(options: create.Options = {}): Promise<Os> {
  return open(options, true)
}

/**
 * Install only explicit programs. The `zembed/lite` entry exports this as `Os.create`.
 * @example
 * ```ts
 * // Start without interpreters or tools.
 * import { Os } from 'zembed/lite'
 * await using os = await Os.create()
 * ```
 */
export function createLite(options: createLite.Options = {}): Promise<Os> {
  return open(options, false)
}

/** Options for an explicit program list. */
export declare namespace createLite {
  /** Omit programs to start with no interpreters. */
  type Options = create.Options
}

async function open(options: create.Options, includeDefaults: boolean): Promise<Os> {
  keys(options, ['limits', 'programs'])
  const { programs = [] } = options
  if (!Array.isArray(programs) || programs.length > 1) throw new HostError('unsupported')
  const program = programs.length ? programs[0] : undefined
  if (programs.length) {
    if (program?.name !== 'js') throw new HostError('unsupported')
    keys(program, ['cells', 'name', 'tools'])
  }
  const installed = includeDefaults || program !== undefined
  const tools = { ...program?.tools }
  for (const [name, handler] of Object.entries(tools)) {
    if (!name || typeof handler !== 'function') throw new HostError('unsupported')
  }
  const grants = restrict(
    {
      capabilities: Object.freeze({
        hostTools: Object.freeze(Object.keys(tools)),
        languages: Object.freeze(installed ? (['js'] as const) : []),
      }),
      limits: { fuel: 10_000_000_000, memoryBytes: 64 << 20 },
    },
    options.limits === undefined ? {} : { limits: options.limits },
  )
  const controller = new AbortController()
  const defaults = Policy.defaults({ ...program?.cells, signal: controller.signal, tools })
  // Cell.budget includes one extra interval. Never round a machine ceiling up.
  const checks = Math.max(0, Math.floor(grants.limits.fuel / 10_000) - 1)
  const limits = defaults.limits ?? {}
  defaults.limits = {
    ...limits,
    maxChecks: Math.min(limits.maxChecks || checks, checks),
    memoryBytes: Math.min(limits.memoryBytes ?? Infinity, grants.limits.memoryBytes),
  }
  const engine = installed ? await Engine.create(defaults) : undefined
  const machine: Machine = { controller, engine, tools }

  function cells() {
    if (controller.signal.aborted) throw new HostError('closed')
    if (!machine.engine) throw new HostError('denied')
    if (checks < 1) throw new HostError('limit')
    return machine.engine
  }

  async function close() {
    machine.engine = undefined
    machine.controller.abort()
  }

  const root = view(machine, grants)
  return {
    ...root,
    [Symbol.asyncDispose]: close,
    close,
    js: {
      ...root.js,
      restore: (input) => cells().restore(input),
      session: {
        create: (input) => cells().session.create(input),
        restore: (input) => cells().session.restore(input),
      },
      spawn: (input) => cells().spawn(input),
    },
  }
}

/** Creation options. */
export declare namespace create {
  /** Configure programs and their tools. */
  type Options = {
    /** Set ceilings for every run on this machine. */
    limits?: Limits
    /** Supply at most one configuration per program. @default [] */
    programs?: readonly JavaScript[]
  }
}

/** Failure to admit a request. */
export class HostError extends Error {
  /** Stable rejection code. */
  readonly code: 'closed' | 'denied' | 'limit' | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Os.HostError'

  constructor(code: HostError['code']) {
    super(code)
    this.code = code
  }
}
