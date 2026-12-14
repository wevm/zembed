/// <reference lib="esnext.disposable" preserve="true" />
/** Scope private files, JavaScript runs, manual cells and sessions to one owner. @module */
import type { Cells, Output, Tool } from './Cell.js'
import * as Errors from './Errors.js'
import type { Bytes, Files, Permissions } from './Files.js'
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import type * as Volume from './internal/Files.js'
import * as Live from './internal/Mount.js'
import * as Policy from './internal/Policy.js'
import * as Mount from './Mount.js'
import type { Filesystem, JavaScript } from './programs/index.js'

/** Effective grants for this view. */
export type Capabilities = {
  /** Names of the host calls available to this view. */
  readonly hostTools: readonly string[]
  /** Interpreters this view can run. */
  readonly languages: readonly 'js'[]
}

/** One fresh JavaScript module. */
export type Exec = Omit<Scope, 'cwd' | 'mount' | 'permissions'> & {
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
export type Os<name extends Name = Name> = View<name> & {
  /** Close the machine when an `await using` declaration leaves scope. */
  [Symbol.asyncDispose](): Promise<void>
  /** Stop active runs and invalidate all views. Safe to call again. */
  close(): Promise<void>
} & Pick<{ readonly js: Cells }, Extract<name, 'js'>>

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
  /** Absolute private directory for relative paths. */
  cwd?: string
  /** Inherit omitted ceilings individually. */
  limits?: Limits
  /** Replace live grants without expanding them or changing the worker. */
  mount?: Mount.Grants
  /** Replace file grants. An empty object denies all file access. */
  permissions?: Permissions
  /** Keep only these installed programs. Omit to inherit, or pass `[]` to disable all. */
  programs?: readonly Name[]
  /** Keep only these host tools. Omit to inherit, or pass `[]` to disable all. */
  tools?: readonly string[]
}

type Programs =
  | readonly []
  | readonly [JavaScript]
  | readonly [Filesystem]
  | readonly [Filesystem, JavaScript]
  | readonly [JavaScript, Filesystem]
type Name = Programs[number]['name']
type Namespaces = {
  /** Private files without a JavaScript interpreter. */
  readonly fs: Files
  /** Each call starts with fresh globals, zero clocks and the same non-secret random seed. */
  readonly js: {
    /** Reject invalid requests before dispatch. Guest failures return receipts. */
    exec(options: Exec): Promise<Result>
  }
}

/** A view holds no owner operations. */
export type View<name extends Name = Name> = Pick<Namespaces, name> &
  Pick<
    {
      /** Claim the live workspace for this view. A new claim fences all earlier sessions. */
      mount(): Promise<Mount.Session>
    },
    'fs' extends name ? 'mount' : never
  > & {
    /** Effective authority, independent of mutable caller input. */
    readonly capabilities: Capabilities
    /** Return a narrower view or throw `HostError` on expansion. */
    scope(options: Scope): View<name>
  }

type Grants = {
  capabilities: Capabilities
  files?: Volume.View
  fs: boolean
  limits: Required<Limits>
  mount?: Mount.Options
}
type Machine = {
  controller: AbortController
  engine: Awaited<ReturnType<typeof Engine.create>> | undefined
  guard?: Awaited<ReturnType<typeof Live.create>>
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
  const next = { ...base }
  if (programs !== undefined || tools !== undefined) {
    const { hostTools, languages } = base.capabilities
    const allowed: readonly Name[] = base.fs ? [...languages, 'fs'] : languages
    const selected = programs === undefined ? allowed : names(programs, allowed)
    next.fs = selected.includes('fs')
    next.capabilities = Object.freeze({
      hostTools: tools === undefined ? hostTools : names(tools, hostTools),
      languages: selected.includes('js') ? languages : Object.freeze([]),
    })
  }
  if (limits === undefined) return next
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
  next.limits = { fuel, memoryBytes }
  return next
}

function rights(input: Mount.Grants, base?: Mount.Grants) {
  keys(input, ['maxBytes', 'read', 'write'])
  const { maxBytes, read = false, write = false } = input
  if (typeof read !== 'boolean' || typeof write !== 'boolean') throw new HostError('unsupported')
  if (base && ((read && !base.read) || (write && !base.write))) throw new HostError('denied')
  if (!Number.isInteger(maxBytes) || maxBytes <= 0 || maxBytes > (base?.maxBytes ?? 16 << 20))
    throw new HostError('limit')
  return Object.freeze({ maxBytes, read, write })
}

function registration(options: Mount.Options) {
  keys(options, ['binding', 'grants', 'worker'])
  const { binding, grants, worker } = options
  keys(binding, ['incarnation', 'provider', 'tenant', 'workspace'])
  const { incarnation, provider, tenant, workspace } = binding
  if (
    [incarnation, provider, tenant, workspace].some(
      (v) => typeof v !== 'string' || !v || !v.isWellFormed(),
    ) ||
    !worker ||
    [worker.binding, worker.claim, worker.execute].some((fn) => typeof fn !== 'function')
  )
    throw new HostError('unsupported')
  return {
    binding: Object.freeze({ incarnation, provider, tenant, workspace }),
    grants: rights(grants),
    worker,
  }
}

type Installed = Partial<Namespaces> & {
  capabilities: Capabilities
  mount?(): Promise<Mount.Session>
  scope(options: Scope): Installed
}

function view(machine: Machine, grants: Grants): Installed {
  return {
    capabilities: grants.capabilities,
    ...(grants.files && {
      fs: grants.files.fs,
      async mount() {
        if (machine.controller.signal.aborted) throw new Mount.MountError('closed')
        if (!grants.mount || !machine.guard) throw new Mount.MountError('denied')
        const { check } = machine.guard
        return Live.claim(grants.mount, { check, signal: machine.controller.signal })
      },
    }),
    ...(machine.engine && {
      js: {
        exec: async (options: Exec) => {
          if (!machine.engine) throw new HostError('closed')
          keys(options, ['limits', 'programs', 'signal', 'source', 'tools'])
          if (typeof options.source !== 'string') throw new HostError('unsupported')
          return exec(machine, {
            ...restrict(grants, options),
            source: options.source,
            signal: options.signal,
          })
        },
      },
    }),
    scope(options) {
      if (machine.controller.signal.aborted) throw new HostError('closed')
      keys(
        options,
        grants.files
          ? ['cwd', 'limits', 'mount', 'permissions', 'programs', 'tools']
          : ['limits', 'programs', 'tools'],
      )
      const next = restrict(grants, options)
      if (!next.fs) delete next.mount
      if (options.mount !== undefined) {
        if (!next.mount) throw new HostError('denied')
        next.mount = { ...next.mount, grants: rights(options.mount, next.mount.grants) }
      }
      if (grants.files) {
        const files = grants.files.scope(options)
        next.files = next.fs ? files : files.scope({ permissions: {} })
      }
      return view(machine, next)
    },
  }
}

async function exec(
  machine: Machine,
  options: Grants & { source: string; signal: AbortSignal | undefined },
): Promise<Result> {
  const { controller, engine, tools } = machine
  const { capabilities, limits, source } = options
  if (!engine) throw new HostError('closed')
  if (!capabilities.languages.includes('js')) throw new HostError('denied')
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
 * Install JavaScript and private files. Explicit registrations replace matching defaults.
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
export async function create(options: create.Options = {}): Promise<Os> {
  return (await install(options, true)) as Os
}

/**
 * Install only explicit programs. The `zembed/lite` entry exports this as `Os.create`.
 * @example
 * ```ts
 * // Open a private volume without loading JavaScript.
 * import { Os } from 'zembed/lite'
 * import { fs } from 'zembed/programs'
 * await using os = await Os.create({ programs: [fs()] })
 * ```
 */
export function createLite(options?: createLite.Options<readonly []>): Promise<Os<never>>
export function createLite<const P extends Programs>(
  options: createLite.Options<P>,
): Promise<Os<P[number]['name']>>
export function createLite(options: create.Options = {}) {
  return install(options, false)
}

/** Explicit registration options. */
export declare namespace createLite {
  /** File options require a filesystem registration. */
  type Options<P extends Programs = Programs> = Pick<create.Options, 'limits'> &
    (P extends readonly [] ? { programs?: P } : { programs: P }) &
    ('fs' extends P[number]['name'] ? FileOptions : {})
}

async function install(options: create.Options, includeDefaults: boolean) {
  keys(options, ['cwd', 'files', 'limits', 'mounts', 'permissions', 'programs'])
  const { programs = [] } = options
  if (!Array.isArray(programs) || programs.length > 2) throw new HostError('unsupported')
  let js = programs.find((p): p is JavaScript => p?.name === 'js')
  let fs = programs.find((p): p is Filesystem => p?.name === 'fs')
  if (Number(!!fs) + Number(!!js) !== programs.length) throw new HostError('unsupported')
  if (includeDefaults) {
    js ??= { cells: {}, name: 'js', tools: {} }
    fs ??= { name: 'fs' }
  }
  if (js) keys(js, ['cells', 'name', 'tools'])
  if (fs) keys(fs, ['module', 'name'])
  else keys(options, ['limits', 'programs'])
  const tools = { ...js?.tools }
  for (const [name, handler] of Object.entries(tools)) {
    if (!name || typeof handler !== 'function') throw new HostError('unsupported')
  }
  const grants = restrict(
    {
      capabilities: Object.freeze({
        hostTools: Object.freeze(Object.keys(tools)),
        languages: Object.freeze(js ? (['js'] as const) : []),
      }),
      fs: !!fs,
      limits: { fuel: 10_000_000_000, memoryBytes: 64 << 20 },
    },
    options.limits === undefined ? {} : { limits: options.limits },
  )
  const machine: Machine = { controller: new AbortController(), engine: undefined, tools }
  // Snapshot grants and seed bytes before either program can suspend creation.
  const { mounts, ...rest } = options
  if (mounts !== undefined) {
    if (!mounts || typeof mounts !== 'object' || Array.isArray(mounts))
      throw new HostError('unsupported')
    const roots = Reflect.ownKeys(mounts)
    if (roots.length !== 1 || roots[0] !== '/w') throw new HostError('unsupported')
    grants.mount = registration(mounts['/w'])
  }
  const input = fs && structuredClone({ ...rest, programs: undefined })
  if (grants.mount) machine.guard = await Live.create()
  if (js) machine.engine = await openEngine(machine, js, grants)
  const volume =
    fs && input && (await (await import('./internal/Files.js')).create({ ...input, ...fs }))
  if (volume) grants.files = volume.view
  const root = view(machine, grants)
  async function close() {
    machine.engine = undefined
    machine.guard?.close()
    volume?.close()
    machine.controller.abort()
  }
  return {
    ...root,
    [Symbol.asyncDispose]: close,
    close,
    ...(root.js && { js: { ...root.js, ...cells(machine, grants) } }),
  }
}

async function openEngine(machine: Machine, js: JavaScript, grants: Grants) {
  const defaults = Policy.defaults({
    ...js.cells,
    signal: machine.controller.signal,
    tools: machine.tools,
  })
  // Cell.budget includes one extra interval. Never round a machine ceiling up.
  const checks = Math.max(0, Math.floor(grants.limits.fuel / 10_000) - 1)
  const limits = defaults.limits ?? {}
  defaults.limits = {
    ...limits,
    maxChecks: Math.min(limits.maxChecks || checks, checks),
    memoryBytes: Math.min(limits.memoryBytes ?? Infinity, grants.limits.memoryBytes),
  }
  return Engine.create(defaults)
}

function cells(machine: Machine, grants: Grants): Cells {
  function active() {
    if (!machine.engine) throw new HostError('closed')
    if (grants.limits.fuel < 20_000) throw new HostError('limit')
    return machine.engine
  }
  return {
    restore: (input) => active().restore(input),
    session: {
      create: (input) => active().session.create(input),
      restore: (input) => active().session.restore(input),
    },
    spawn: (input) => active().spawn(input),
  }
}

type FileOptions = {
  /** Initial directory. @default '/work' */
  cwd?: string
  /** Seed absolute paths under /work, including their parent directories. */
  files?: Readonly<Record<string, Bytes>>
  /** Register exactly one live root. Private file permissions never grant access. */
  mounts?: {
    /** Worker, binding and grants for the live workspace. */
    readonly '/w': Mount.Options
  }
  /** File access defaults to private reads and writes. */
  permissions?: Permissions
}

/** Creation options. */
export declare namespace create {
  /** Register each program at most once. */
  type Options<P extends Programs = Programs> = FileOptions & {
    /** Set ceilings for every run on this machine. */
    limits?: Limits
    /** Replace matching defaults and grant registered host calls. @default [] */
    programs?: P
  }
}

/** Failure to admit a request. */
export class HostError extends Error {
  /** Stable rejection code. */
  readonly code:
    | 'closed'
    | 'denied'
    | 'invalid-path'
    | 'invalid-range'
    | 'invalid-text'
    | 'limit'
    | 'not-found'
    | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Os.HostError'

  constructor(code: HostError['code']) {
    super(code)
    this.code = code
  }
}
