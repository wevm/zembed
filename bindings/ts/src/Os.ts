/** Scope fresh JavaScript runs to a fixed registry and one owner lifetime. @module */
import * as Errors from './Errors.js'
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import type { JavaScript } from './programs/index.js'
import type { Output, Tool } from './Runtime.js'

/** Effective grants for this view. */
export type Capabilities = {
  /** Granted host calls in permission order. */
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
  /** Positive fuel units, including prelude setup. @default 10000000000 */
  fuel?: number
  /** Guest heap in bytes, at least 2 MiB to fit all three built-in images. @default 67108864 */
  memoryBytes?: number
}

/** Only the owner can close the machine. */
export type Os = View & {
  /** Stop active runs and invalidate all views. Safe to call again. */
  close(): Promise<void>
}

/** Omitted fields in an explicit grant allow nothing. */
export type Permissions = {
  /** Allowed embedded interpreters. */
  run?: readonly 'js'[]
  /** Allowed names from the installed registry. */
  tools?: readonly string[]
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
  /** Omit to inherit. An explicit object replaces the entire grant. */
  permissions?: Permissions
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
  spawn: Awaited<ReturnType<typeof Engine.isolated>> | undefined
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
  const { permissions, limits } = options
  if (permissions === undefined && limits === undefined) return base
  let capabilities = base.capabilities
  if (permissions !== undefined) {
    keys(permissions, ['run', 'tools'])
    const { run = [], tools = [] } = permissions
    capabilities = Object.freeze({
      hostTools: names(tools, capabilities.hostTools),
      languages: names(run, capabilities.languages),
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
        if (!machine.spawn) throw new HostError('closed')
        keys(options, ['source', 'permissions', 'limits', 'signal'])
        if (typeof options.source !== 'string') throw new HostError('unsupported')
        return exec(machine, {
          ...restrict(grants, options),
          source: options.source,
          signal: options.signal,
        })
      },
    },
    scope(options) {
      if (!machine.spawn) throw new HostError('closed')
      keys(options, ['permissions', 'limits'])
      return view(machine, restrict(grants, options))
    },
  }
}

async function exec(
  machine: Machine,
  options: Grants & { source: string; signal: AbortSignal | undefined },
): Promise<Result> {
  const { controller, spawn, tools } = machine
  const { capabilities, limits, source } = options
  if (!spawn) throw new HostError('closed')
  if (!capabilities.languages.includes('js')) throw new HostError('denied')
  const signal = options.signal
    ? AbortSignal.any([controller.signal, options.signal])
    : controller.signal
  let limit: Extract<Result, { status: 'limited' }>['limit'] | undefined
  function onLimit(value: NonNullable<typeof limit>) {
    limit = value
  }
  try {
    const { output, status } = await Driver.run(() => spawn({ ...limits, onLimit, source }), {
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
    })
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
 * Load one JavaScript reactor. By default only the installed interpreter can run.
 * Unsupported options, invalid limits and unknown grants throw `HostError` before execution.
 * @example
 * ```ts
 * // Register and grant a host call separately.
 * import { Os } from 'zembed'
 * import { javascript } from 'zembed/programs'
 * const os = await Os.create({
 *   programs: [javascript({ tools: { price: () => 21 } })],
 *   permissions: { run: ['js'], tools: ['price'] },
 * })
 * try {
 *   await os.js.exec({ source: 'text(2 * await tools.price())' })
 * } finally {
 *   await os.close()
 * }
 * ```
 */
export async function create(options: create.Options): Promise<Os> {
  keys(options, ['programs', 'permissions', 'limits'])
  const { programs } = options
  if (!Array.isArray(programs) || programs.length !== 1 || programs[0]?.name !== 'js')
    throw new HostError('unsupported')
  keys(programs[0], ['name', 'tools'])
  const tools = { ...programs[0].tools }
  for (const [name, handler] of Object.entries(tools)) {
    if (!name || typeof handler !== 'function') throw new HostError('unsupported')
  }
  const grants = restrict(
    {
      capabilities: { hostTools: Object.keys(tools), languages: ['js'] },
      limits: { fuel: 10_000_000_000, memoryBytes: 64 << 20 },
    },
    {
      ...options,
      permissions: options.permissions === undefined ? { run: ['js'] } : options.permissions,
    },
  )
  const machine: Machine = {
    controller: new AbortController(),
    spawn: await Engine.isolated(),
    tools,
  }
  return {
    ...view(machine, grants),
    async close() {
      machine.spawn = undefined
      machine.controller.abort()
    },
  }
}

/** Creation options. */
export declare namespace create {
  /** Register one interpreter before granting access to its tools. */
  type Options = Scope & {
    /** Install the JavaScript namespace. */
    programs: readonly [JavaScript]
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
