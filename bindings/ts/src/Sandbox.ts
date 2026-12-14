/// <reference lib="esnext.disposable" preserve="true" />
/** Scope private files, JavaScript runs, manual cells and sessions to one owner. @module */
import type { Cells, Json, Output, Tool } from './Cell.js'
import * as Errors from './Errors.js'
import type { Bytes, Files, Permissions } from './Files.js'
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import type * as Volume from './internal/Files.js'
import * as Policy from './internal/Policy.js'
import type { Filesystem, Invocation, JavaScript, Program } from './programs/index.js'

/** Effective grants for this view. */
export type Capabilities = {
  /** Private working directory, absent without the filesystem grant. */
  readonly cwd?: string
  /** Effective ceilings for a fresh run. */
  readonly limits: Readonly<Required<Limits>>
  /** Effective roots, absent without the filesystem grant. */
  readonly permissions?: Readonly<Required<Permissions>>
  /** Custom namespaces available to this view. */
  readonly programs: readonly string[]
  /** Interpreters this view can run. */
  readonly languages: readonly 'js'[]
}

/** One fresh JavaScript module. */
export type Exec = Omit<Scope, 'cwd' | 'permissions'> & {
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

/** Only the owner can close the sandbox. */
export type Sandbox<name extends Name = Name, custom extends Program = never> = Surface<
  name,
  custom
> & {
  /** Close the sandbox when an `await using` declaration leaves scope. */
  [Symbol.asyncDispose](): Promise<void>
  /** Stop active runs and invalidate all views. Safe to call again. */
  close(): Promise<void>
  /** The stored sandbox name, absent on a volatile sandbox. */
  readonly id?: string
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
  /** Replace file grants. An empty object denies all file access. */
  permissions?: Permissions
  /** Keep only these installed programs. Omit to inherit, or pass `[]` to disable all. */
  programs?: readonly string[]
}

type Bound<P extends Program> = {
  readonly [T in P as T['name']]: {
    readonly [K in keyof T['actions']]: T['actions'][K] extends (...args: infer A) => infer R
      ? (...args: A extends [] ? [] : [input: A[0]]) => Promise<Awaited<R>>
      : never
  }
}
type Builtins =
  | readonly []
  | readonly [JavaScript]
  | readonly [Filesystem]
  | readonly [Filesystem, JavaScript]
  | readonly [JavaScript, Filesystem]
type Name = Builtins[number]['name']
type Programs = readonly (Filesystem | JavaScript | Program)[]
type Valid<P extends Programs> = Extract<P[number], Program> extends never ? Builtins : Programs
type Selected<P extends Programs> = Extract<P[number], Filesystem | JavaScript>['name']
type Namespaces = {
  /** Private files without a JavaScript interpreter. */
  readonly fs: Files
  /** Each call starts with fresh globals, zero clocks and the same non-secret random seed. */
  readonly js: {
    /** Reject invalid requests before dispatch. Guest failures return receipts. */
    exec(options: Exec): Promise<Result>
  }
}

/** Revoking a view also revokes its descendants, without closing siblings. */
export type View<name extends Name = Name, custom extends Program = never> = Surface<
  name,
  custom
> & {
  /** Cancel runs and refuse new work. Already dispatched effects may still settle. */
  revoke(): void
}

type Surface<name extends Name, custom extends Program> = Bound<custom> &
  Pick<Namespaces, name> & {
    /** Effective authority, independent of mutable caller input. */
    readonly capabilities: Capabilities
    /** Return a narrower view or throw `HostError` on expansion. */
    scope(options: Scope): View<name, custom>
  }

type Grants = {
  capabilities: Pick<Capabilities, 'languages' | 'programs'>
  revoked?: AbortSignal
  files?: Volume.View
  fs: boolean
  limits: Required<Limits>
}
type Machine = {
  active: number
  controller: AbortController
  engine: Awaited<ReturnType<typeof Engine.create>> | undefined
  programs: readonly Program[]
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
  const { limits, programs } = options
  const next = { ...base }
  if (programs !== undefined) {
    const { programs: custom, languages } = base.capabilities
    const allowed = [...languages, ...custom]
    if (base.fs) allowed.push('fs')
    const selected = names(programs, allowed)
    next.fs = selected.includes('fs')
    next.capabilities = Object.freeze({
      programs: Object.freeze(custom.filter((name) => selected.includes(name))),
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

type Installed = Partial<Namespaces> & {
  capabilities: Capabilities
  scope(options: Scope): Installed
}

function capture(programs: Programs) {
  const result: Program[] = []
  const reserved = new Set(['capabilities', 'close', 'id', 'invoke', 'revoke', 'scope'])
  for (const item of programs) {
    if (!item || typeof item !== 'object') throw new HostError('unsupported')
    if (item.name === 'js' || item.name === 'fs') continue
    if (
      !('actions' in item) ||
      !item.actions ||
      typeof item.actions !== 'object' ||
      Array.isArray(item.actions)
    )
      throw new HostError('unsupported')
    const { name } = item
    const actions = { ...item.actions }
    const entries = Object.entries(actions)
    if (reserved.has(name) || !entries.length || entries.some(([, fn]) => typeof fn !== 'function'))
      throw new HostError('unsupported')
    for (const key of [name, ...Object.keys(actions)]) {
      if (
        typeof key !== 'string' ||
        !/^[a-zA-Z_][a-zA-Z_0-9]*$/.test(key) ||
        key === 'then' ||
        Object.hasOwn(Object.prototype, key)
      )
        throw new HostError('unsupported')
    }
    reserved.add(name)
    result.push({ actions, name })
  }
  return result
}

type Caller = {
  budget: ReturnType<typeof budget>
  depth: number
  reserved?: boolean
  signal: AbortSignal
}

const encoder = new TextEncoder()
function budget() {
  return { bytes: 64 << 20, calls: 256, id: 0 }
}

function charge(shared: Caller['budget'], value: Json) {
  const json = JSON.stringify(value)
  const bytes = /\P{ASCII}/u.test(json) ? encoder.encode(json).length : json.length
  if (bytes > shared.bytes) return false
  shared.bytes -= bytes
  return true
}

function reserve(shared: Caller['budget'], input: Json) {
  if (!shared.calls || !charge(shared, input)) return false
  shared.calls--
  return true
}

function fileActions(grants: Grants): Program['actions'] {
  const files = grants.files
  return {
    async readText(input, context) {
      if (!files || !grants.fs) throw new HostError('denied')
      if (
        !input ||
        typeof input !== 'object' ||
        !('path' in input) ||
        typeof input.path !== 'string'
      )
        throw new HostError('unsupported')
      const { text, truncated } = await files.during(context.signal).readText({ path: input.path })
      return { text, truncated }
    },
    async writeText(input, context) {
      if (!files || !grants.fs) throw new HostError('denied')
      if (
        !input ||
        typeof input !== 'object' ||
        !('path' in input) ||
        typeof input.path !== 'string' ||
        !('text' in input) ||
        typeof input.text !== 'string'
      )
        throw new HostError('unsupported')
      const { status } = await files
        .during(context.signal)
        .writeText({ path: input.path, text: input.text })
      return { status }
    },
  }
}

type Methods = Record<string, Record<string, (input?: Json) => Promise<Json>>>

// Only a top-level invocation owns a new budget. A retained handle expires with its action.
function bindAction(
  machine: Machine,
  grants: Grants,
  name: string,
  handler: Program['actions'][string],
) {
  return async (input: Json = null, parent?: Caller) => {
    if (machine.controller.signal.aborted || grants.revoked?.aborted) throw new HostError('closed')
    if (name !== 'fs' && !grants.capabilities.programs.includes(name)) throw new HostError('denied')
    const caller: Caller = parent ?? {
      budget: budget(),
      depth: 0,
      signal: machine.controller.signal,
    }
    if (caller.signal.aborted) throw new HostError('closed')
    const shared = caller.budget
    const depth = caller.depth + 1
    if (depth > 16 || (!caller.reserved && !reserve(shared, input))) throw new HostError('limit')
    // Cancellation cannot reclaim a slot from a callback that is still running.
    if (machine.active >= 256) throw new HostError('limit')
    machine.active++
    const id = ++shared.id
    // Only an observed signal or a delegated handle needs its own cancellation source.
    let lifetime: AbortController | undefined
    let signal: AbortSignal | undefined
    let expired = false
    function childSignal() {
      if (signal) return signal
      if (expired) return (signal = AbortSignal.abort())
      lifetime = new AbortController()
      const sources = [caller.signal, lifetime.signal]
      if (grants.revoked) sources.push(grants.revoked)
      return (signal = AbortSignal.any(sources))
    }
    let scoped: Invocation['sandbox'] | undefined
    try {
      const value = await handler(input, {
        id,
        get signal() {
          return childSignal()
        },
        get sandbox() {
          if (scoped) return scoped
          const child = { budget: shared, depth, signal: childSignal() }
          return (scoped = actions(machine, grants, child) as Invocation['sandbox'])
        },
      })
      if (caller.signal.aborted || grants.revoked?.aborted) throw new HostError('closed')
      if (!charge(shared, value)) throw new HostError('limit')
      return value
    } finally {
      machine.active--
      expired = true
      lifetime?.abort()
    }
  }
}

function actions(machine: Machine, grants: Grants, parent?: Caller) {
  const result: Methods = {}
  const programs = parent
    ? [...machine.programs, { name: 'fs', actions: fileActions(grants) }]
    : machine.programs
  for (const { name, actions: handlers } of programs) {
    const methods: Methods[string] = {}
    result[name] = methods
    for (const [key, handler] of Object.entries(handlers)) {
      const invoke = bindAction(machine, grants, name, handler)
      methods[key] = (input) => invoke(input, parent)
    }
  }
  return result
}

function routes(machine: Machine, grants: Grants, admitted?: Caller['budget']) {
  if (!grants.capabilities.languages.includes('js')) throw new HostError('denied')
  const tools: Record<string, Tool> = {}
  const shared = admitted ?? budget()
  for (const { name, actions: handlers } of [
    ...machine.programs,
    { name: 'fs', actions: fileActions(grants) },
  ]) {
    if (name === 'fs' ? !grants.fs : !grants.capabilities.programs.includes(name)) continue
    for (const [key, handler] of Object.entries(handlers)) {
      const invoke = bindAction(machine, grants, name, handler)
      tools[`${name}.${key}`] = (input, context) => {
        return invoke(input, {
          budget: shared,
          depth: 0,
          reserved: !!admitted,
          signal: context.signal,
        })
      }
    }
  }
  return tools
}

function view(machine: Machine, grants: Grants): Installed {
  const files = grants.fs && grants.files
  return {
    ...actions(machine, grants),
    capabilities: Object.freeze({
      ...grants.capabilities,
      limits: Object.freeze(grants.limits),
      ...(files && { cwd: files.cwd, permissions: files.permissions }),
    }),
    ...(grants.files && { fs: grants.files.fs }),
    ...(machine.engine && {
      js: {
        exec: async (options: Exec) => {
          if (!machine.engine || grants.revoked?.aborted) throw new HostError('closed')
          keys(options, ['limits', 'programs', 'signal', 'source'])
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
      if (machine.controller.signal.aborted || grants.revoked?.aborted)
        throw new HostError('closed')
      keys(
        options,
        grants.files ? ['cwd', 'limits', 'permissions', 'programs'] : ['limits', 'programs'],
      )
      const next = restrict(grants, options)
      const controller = new AbortController()
      next.revoked = grants.revoked
        ? AbortSignal.any([grants.revoked, controller.signal])
        : controller.signal
      if (grants.files) {
        const files = grants.files.scope(options, next.revoked)
        next.files = next.fs ? files : files.scope({ permissions: {} }, next.revoked)
      }
      return { ...view(machine, next), revoke: () => controller.abort() }
    },
  }
}

async function exec(
  machine: Machine,
  options: Grants & { source: string; signal: AbortSignal | undefined },
): Promise<Result> {
  const { controller, engine } = machine
  const { limits, source } = options
  if (!engine) throw new HostError('closed')
  // Reject a missing interpreter before guest failures become execution receipts.
  const shared = budget()
  const tools = routes(machine, options, shared)
  const owner = controller.signal
  const scope = options.revoked ? AbortSignal.any([owner, options.revoked]) : owner
  const signal = options.signal ? AbortSignal.any([scope, options.signal]) : scope
  let limit: Extract<Result, { status: 'limited' }>['limit'] | undefined
  function onLimit(value: NonNullable<typeof limit>) {
    limit = value
  }
  try {
    const { output, status } = await Driver.run(
      () => engine.isolated({ ...limits, onLimit, source }),
      {
        admit(call) {
          if (call.type === 'timer' || !Object.hasOwn(tools, call.name))
            throw new HostError('denied')
          return reserve(shared, call.input)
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
 * import { Sandbox } from 'zembed'
 * import { program } from 'zembed/programs'
 *
 * await using sandbox = await Sandbox.create({
 *   programs: [program({ name: 'market', actions: { price: () => 21 } })],
 * })
 * await sandbox.js.exec({ source: 'text(2 * await sandbox.market.price())' })
 * ```
 */
export function create<const P extends Programs = readonly []>(
  options?: create.Options<P>,
): Promise<Sandbox<Name, Extract<P[number], Program>>>
export function create(options: create.Options = {}) {
  return install(options, true)
}

/**
 * Install only explicit programs. The `zembed/lite` entry exports this as `Sandbox.create`.
 * @example
 * ```ts
 * // Open a private volume without loading JavaScript.
 * import { Sandbox } from 'zembed/lite'
 * import { fs } from 'zembed/programs'
 * await using sandbox = await Sandbox.create({ programs: [fs()] })
 * ```
 */
export function createLite(options?: createLite.Options<readonly []>): Promise<Sandbox<never>>
export function createLite<const P extends Programs>(
  options: createLite.Options<P>,
): Promise<Sandbox<Selected<P>, Extract<P[number], Program>>>
export function createLite(options: create.Options = {}) {
  return install(options, false)
}

/** Explicit registration options. */
export declare namespace createLite {
  /** File options require a filesystem registration. */
  type Options<P extends Programs = Programs> = Pick<create.Options, 'limits'> &
    (P extends readonly [] ? { programs?: P } : { programs: P & Valid<P> }) &
    ('fs' extends Selected<P> ? FileOptions : {})
}

/**
 * Verify and claim private files and edit receipts. JavaScript starts fresh.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { memory } from 'zembed/stores'
 * const store = memory()
 * await using sandbox = await Sandbox.create({ files: { '/work/log': 'A' }, store })
 * await using next = await Sandbox.restore({ store })
 * await next.fs.readText({ path: 'log' })
 * ```
 */
export function restore<const P extends Programs = readonly []>(
  options: restore.Options<P>,
): Promise<Sandbox<Name, Extract<P[number], Program>>>
export function restore(options: restore.Options) {
  return install(options, true, true)
}

/** Restore never seeds files or creates a missing sandbox. */
export declare namespace restore {
  /** Use the same grants and initial directory as at creation. */
  type Options<P extends Programs = Programs> = Omit<create.Options<P>, 'files'> & { store: Store }
}

/**
 * Claim an existing sandbox with an explicit filesystem registration.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed/lite'
 * import { fs } from 'zembed/programs'
 * import { memory } from 'zembed/stores'
 * const store = memory()
 * await using sandbox = await Sandbox.create({ programs: [fs()], store })
 * await using next = await Sandbox.restore({ programs: [fs()], store })
 * ```
 */
export function restoreLite<const P extends Programs>(
  options: restore.Options<P> & { programs: 'fs' extends Selected<P> ? P : never },
): Promise<Sandbox<Selected<P>, Extract<P[number], Program>>>
export function restoreLite(options: restore.Options) {
  return install(options, false, true)
}

async function install(options: create.Options, includeDefaults: boolean, claim = false) {
  keys(options, ['cwd', 'files', 'id', 'limits', 'permissions', 'programs', 'store'])
  const { store, id = store ? 'default' : undefined } = options
  if (
    (claim && options.files !== undefined) ||
    (!store && (claim || 'id' in options || 'store' in options))
  )
    throw new HostError('unsupported')
  const { programs = [] } = options
  if (!Array.isArray(programs)) throw new HostError('unsupported')
  let js = programs.find((p): p is JavaScript => p?.name === 'js')
  let fs = programs.find((p): p is Filesystem => p?.name === 'fs')
  const custom = capture(programs)
  if (Number(!!fs) + Number(!!js) + custom.length !== programs.length)
    throw new HostError('unsupported')
  if (includeDefaults) {
    js ??= { cells: {}, name: 'js' }
    fs ??= { name: 'fs' }
  }
  if (js) keys(js, ['cells', 'name'])
  if (fs) keys(fs, ['module', 'name'])
  else keys(options, ['limits', 'programs'])
  const grants = restrict(
    {
      capabilities: Object.freeze({
        programs: Object.freeze(custom.map((p) => p.name)),
        languages: Object.freeze(js ? (['js'] as const) : []),
      }),
      fs: !!fs,
      limits: { fuel: 10_000_000_000, memoryBytes: 64 << 20 },
    },
    options.limits === undefined ? {} : { limits: options.limits },
  )
  const machine: Machine = {
    active: 0,
    controller: new AbortController(),
    engine: undefined,
    programs: custom,
  }
  // Snapshot grants and seed bytes before either program can suspend creation.
  const input =
    fs &&
    structuredClone({
      ...options,
      programs: undefined,
      store: undefined,
    })
  if (js) machine.engine = await openEngine(machine, js, grants)
  const volume =
    fs &&
    input &&
    (await (await import('./internal/Files.js')).create({ ...input, ...fs, claim, id, store }))
  if (volume) grants.files = volume.view
  const root = view(machine, grants)
  async function close() {
    machine.engine = undefined
    machine.controller.abort()
    await volume?.close()
  }
  return {
    ...root,
    ...(id === undefined ? {} : { id }),
    [Symbol.asyncDispose]: close,
    close,
    ...(root.js && { js: { ...root.js, ...cells(machine, grants) } }),
  }
}

async function openEngine(machine: Machine, js: JavaScript, grants: Grants) {
  const defaults = Policy.defaults({
    ...js.cells,
    signal: machine.controller.signal,
    routes: (programs) => routes(machine, programs ? restrict(grants, { programs }) : grants),
  })
  // Cell.budget includes one extra interval. Never round a sandbox ceiling up.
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

/** Immutable content addressed by SHA-256. */
export type Block = {
  /** Owned bytes. */
  data: Uint8Array
  /** Raw 32-byte digest. */
  digest: Uint8Array
}

/** One trusted tenant. Never pass this capability to a guest. */
export type Store = {
  /** Atomically publish the final batch, head and witness only from the expected token. */
  compareExchange(options: {
    blocks: readonly Block[]
    expected: string | null
    head: Uint8Array
    id: string
  }): Promise<
    { status: 'stored'; token: string } | { status: 'conflict' | 'replayed' | 'uncertain' }
  >
  /** Host-managed 32-byte authentication key. Keep it outside the database. */
  readonly key: Uint8Array
  /** Return a consistent owned pair. Null means absent. */
  load(id: string): Promise<{ head: Uint8Array; token: string } | null>
  /** Return owned bytes or fail without synthesizing missing data. */
  readBlock(options: { digest: Uint8Array; id: string }): Promise<Uint8Array>
  /** Stage immutable blocks durably before returning. */
  writeBlocks(options: { blocks: readonly Block[]; id: string }): Promise<void>
}

type FileOptions = {
  /** Initial directory. @default '/work' */
  cwd?: string
  /** Seed absolute paths under /work, including their parent directories. */
  files?: Readonly<Record<string, Bytes>>
  /** Select a stored sandbox by name. @default 'default' */
  id?: string
  /** File access defaults to private reads and writes. */
  permissions?: Permissions
  /** Keep private files and edit receipts across owners. Omit for a volatile sandbox. */
  store?: Store
}

/** Creation options. */
export declare namespace create {
  /** Register each program at most once. */
  type Options<P extends Programs = Programs> = FileOptions & {
    /** Set ceilings for every run on this sandbox. */
    limits?: Limits
    /** Replace matching defaults and grant registered host calls. @default [] */
    programs?: P & Valid<P>
  }
}

/** Failure to admit a request. */
export class HostError extends Error {
  /** Stable rejection code. */
  readonly code:
    | 'already-exists'
    | 'closed'
    | 'corrupt'
    | 'denied'
    | 'gap'
    | 'invalid-path'
    | 'invalid-range'
    | 'invalid-text'
    | 'limit'
    | 'mismatch'
    | 'not-found'
    | 'ownership-lost'
    | 'retired'
    | 'storage'
    | 'uncertain'
    | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Sandbox.HostError'

  constructor(code: HostError['code']) {
    super(code)
    this.code = code
  }
}
