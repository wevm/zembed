/// <reference lib="esnext.disposable" preserve="true" />
/** Scope private files, JavaScript runs, manual cells and sessions to one owner. @module */
import type * as Cell from './Cell.js'
import type { Cells, Json, ActionHandler } from './Cell.js'
import type { Bytes, Files, Permissions, WholeFile } from './Files.js'
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import * as Journal from './internal/Journal.js'
import type * as Volume from './internal/Files.js'
import * as Policy from './internal/Policy.js'
import * as Errors from './Errors.js'
import type * as ShellTypes from './Shell.js'
import type {
  Definition,
  Filesystem,
  Invocation,
  JavaScript,
  Network,
  Shell,
  StandardSchema,
  Tool,
} from './tools/index.js'

/** Effective grants for this view. */
export type Capabilities = {
  /** Private working directory, absent without the filesystem grant. */
  readonly cwd?: string
  /** Environment variable names that Node runs read from `process.env`. */
  readonly env: readonly string[]
  /** Effective ceilings for a fresh run. */
  readonly limits: Readonly<Required<Limits>>
  /** Hostnames that guest `fetch` may reach over HTTPS. Requires `network()`. */
  readonly net: readonly string[]
  /** Effective roots, absent without the filesystem grant. */
  readonly permissions?: Readonly<Required<Omit<Permissions, 'env' | 'net'>>>
  /** Custom namespaces available to this view, and `net` when `network()` is installed. */
  readonly tools: readonly string[]
  /** Interpreters this view can run. Guests reach only `js` through `sandbox`. */
  readonly languages: readonly ('js' | 'sh')[]
}

/** Options for a fresh JavaScript module. */
export type Exec = Omit<Scope, 'cwd' | 'permissions'> &
  Pick<Cell.spawn.Options, 'bytes' | 'context'> & {
    /**
     * Name this run's effects. On a sandbox with a store, each `fetch` hop is saved under the
     * name, the order of the run's `fetch` calls and the hop. A rerun with the same name
     * returns saved replies. A hop sent without a saved reply refuses as `Uncertain` and never
     * goes out again. Requires a store.
     */
    id?: string
    /** Receive each event in emission order, including `cell.emit` messages. */
    onEvent?: (event: Cell.CellEvent) => void
    /** Cancel before starting, between slices or during a tool wait. */
    signal?: AbortSignal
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
export type Sandbox<name extends Name = Default, custom extends Tool = never> = Surface<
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

/** The outcome of a run. A guest parent receives the same JSON from `js.exec`. */
export type Result = Cell.Result

/** Restrictions on a view or an individual run. */
export type Scope = {
  /** Absolute private directory for relative paths. */
  cwd?: string
  /** Inherit omitted ceilings individually. */
  limits?: Limits
  /** Replace file roots when `read` or `write` is present. Narrow `env` and `net`. */
  permissions?: Permissions
  /** Keep only these installed tools. Omit to inherit, or pass `[]` to disable all. */
  tools?: readonly string[]
}

type Bound<P extends Tool> = {
  readonly [T in P as T['name']]: {
    readonly [K in keyof T['actions']]: Method<T['actions'][K]>
  }
}
// An object action takes its schema's input, or JSON without one.
type Method<action> = action extends { readonly run: (...args: never) => infer R }
  ? action extends { readonly input: infer S extends StandardSchema }
    ? (input: StandardSchema.Input<S>) => Promise<Awaited<R>>
    : (input?: Json) => Promise<Awaited<R>>
  : action extends (...args: infer A) => infer R
    ? (...args: A extends [] ? [] : [input: A[0]]) => Promise<Awaited<R>>
    : never
// Capture turns each action into a handler that parses its input first.
type Handler = ((input: Json, context: Invocation) => Json | Promise<Json>) &
  Pick<Definition, 'description' | 'input'>
type Captured = Omit<Tool, 'actions'> & { readonly actions: Readonly<Record<string, Handler>> }
type Builtins =
  | readonly []
  | readonly [JavaScript]
  | readonly [Filesystem]
  | readonly [Filesystem, JavaScript]
  | readonly [JavaScript, Filesystem]
type Default = Builtins[number]['name']
type Name = Default | 'sh'
type Tools = readonly (Filesystem | JavaScript | Network | Shell | Tool)[]
type Valid<P extends Tools> =
  Extract<P[number], Network | Shell | Tool> extends never ? Builtins : Tools
type Selected<P extends Tools> = Extract<P[number], Filesystem | JavaScript | Shell>['name']
type Namespaces = {
  /** Private files without a JavaScript interpreter. */
  readonly fs: Files
  /** Each call starts with fresh globals and reads the sandbox's clock and random sources. */
  readonly js: {
    /** Reject invalid requests before dispatch. Guest failures return receipts. */
    exec(source: string, options?: Exec): Promise<Result>
  }
  /** Shell scripts on the view's private files. */
  readonly sh: ShellTypes.Shell
}

/** Revoking a view also revokes its descendants, without closing siblings. */
export type View<name extends Name = Default, custom extends Tool = never> = Surface<
  name,
  custom
> & {
  /** Cancel runs and refuse new work. Already dispatched effects may still settle. */
  revoke(): void
}

type Surface<name extends Name, custom extends Tool> = Bound<custom> &
  Pick<Namespaces, name> & {
    /** Effective authority, independent of mutable caller input. */
    readonly capabilities: Capabilities
    /**
     * Return one TypeScript declaration of the tools this view grants, for a model or for a
     * type checker the host runs. Cells erase types and never check them. Each action declares
     * its description and its schema's Standard JSON Schema. A schema without one declares an
     * `unknown` input. Throws `HostError` with `unsupported` for a schema nested past 127 levels.
     */
    declarations(): Promise<string>
    /** Return a narrower view or throw `HostError` on expansion. */
    scope(options: Scope): View<name, custom>
  }

type Grants = {
  capabilities: Pick<Capabilities, 'languages' | 'tools'>
  env: Readonly<Record<string, string>>
  net: readonly string[]
  revoked?: AbortSignal
  files?: Volume.View
  fs: boolean
  limits: Required<Limits>
}
type Machine = {
  /** False when only the shell opened the volume, so the view has no `fs`. */
  files: boolean
  /** The volume runs on the shell image. */
  shell: boolean
  active: number
  controller: AbortController
  engine: Awaited<ReturnType<typeof Engine.create>> | undefined
  /** Network receipts beside the private files. Absent without a store. */
  journal: Journal.Journal | undefined
  network: Network['transport'] | undefined
  /** The compiled declaration renderer, loaded on the first `declarations` call. */
  declarations?: Promise<WebAssembly.Module>
  tools: readonly Captured[]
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
  const { limits, tools } = options
  const next = { ...base }
  const net = options.permissions?.net
  if (net !== undefined) next.net = names(net, base.net)
  const env = options.permissions?.env
  if (env !== undefined) {
    const kept = names(env, Object.keys(base.env))
    next.env = Object.freeze(Object.fromEntries(kept.map((name) => [name, base.env[name]!])))
  }
  if (tools !== undefined) {
    const { tools: custom, languages } = base.capabilities
    const allowed = [...languages, ...custom]
    if (base.fs) allowed.push('fs')
    const selected = names(tools, allowed)
    next.fs = selected.includes('fs')
    next.capabilities = Object.freeze({
      tools: Object.freeze(custom.filter((name) => selected.includes(name))),
      languages: Object.freeze(languages.filter((name) => selected.includes(name))),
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
  declarations(): Promise<string>
  scope(options: Scope): Installed
}

function capture(tools: Tools) {
  const result: Captured[] = []
  const reserved = new Set([
    'capabilities',
    'close',
    'declarations',
    'id',
    'invoke',
    'revoke',
    'scope',
  ])
  for (const item of tools) {
    if (!item || typeof item !== 'object') throw new HostError('unsupported')
    if (['fs', 'js', 'net', 'sh'].includes(item.name)) continue
    if (
      !('actions' in item) ||
      !item.actions ||
      typeof item.actions !== 'object' ||
      Array.isArray(item.actions)
    )
      throw new HostError('unsupported')
    const { name } = item
    const actions: Record<string, Handler> = {}
    for (const [key, action] of Object.entries(item.actions)) actions[key] = handler(action)
    if (reserved.has(name) || !Object.keys(actions).length) throw new HostError('unsupported')
    for (const key of [name, ...Object.keys(actions)]) {
      if (
        typeof key !== 'string' ||
        !/^[a-zA-Z_][a-zA-Z_0-9]*$/.test(key) ||
        key === 'then' ||
        Object.hasOwn(Object.prototype, key)
      )
        throw new HostError('unsupported')
    }
    if (item.sync !== undefined && typeof item.sync !== 'boolean')
      throw new HostError('unsupported')
    reserved.add(name)
    result.push({ actions, name, ...(item.sync && { sync: true }) })
  }
  return result
}

// A plain function runs as it is. An object runs `run` on its schema's output.
function handler(action: unknown): Handler {
  if (typeof action === 'function') return (input, context) => action(input, context)
  if (!action || typeof action !== 'object' || Array.isArray(action))
    throw new HostError('unsupported')
  const { description, input, run } = action as Partial<Record<keyof Definition, unknown>>
  if (typeof run !== 'function') throw new HostError('unsupported')
  if (description !== undefined && typeof description !== 'string')
    throw new HostError('unsupported')
  const described = description === undefined ? {} : { description }
  if (input === undefined)
    return Object.assign((value: Json, context: Invocation) => run(value, context), described)
  if (typeof (input as Partial<StandardSchema>)['~standard']?.validate !== 'function')
    throw new HostError('unsupported')
  const schema = input as StandardSchema
  return Object.assign(parse(schema, run as Definition['run']), { ...described, input: schema })
}

function parse(schema: StandardSchema, run: Definition['run']) {
  const finish = (parsed: StandardSchema.Result<unknown>, context: Invocation) => {
    if (parsed.issues) {
      const issues = parsed.issues.map((issue) => {
        const path = (issue.path ?? [])
          .map((part) => String(typeof part === 'object' ? part.key : part))
          .join('.')
        return path ? `${path}: ${issue.message}` : issue.message
      })
      throw new Errors.ActionError(issues.join(', '))
    }
    return run(parsed.value as Json, context)
  }
  return (input: Json, context: Invocation) => {
    const parsed = schema['~standard'].validate(input)
    if (parsed instanceof Promise) return parsed.then((result) => finish(result, context))
    return finish(parsed, context)
  }
}

type Caller = {
  budget: ReturnType<typeof budget>
  depth: number
  reserved?: boolean
  signal: AbortSignal
}

const encoder = new TextEncoder()
function budget(
  charges = {
    bytes: 64 << 20,
    calls: 256,
    id: 0,
    // The named run whose fetch calls the journal counts, shared by the whole call tree.
    journal: undefined as { next: number; run: string } | undefined,
    output: 0,
  },
) {
  // Each waiting cell lends its own branch. Only the counters span all branches.
  return {
    charges,
    notify: undefined as ((event: Cell.CellEvent) => void) | undefined,
    release: undefined as (() => void) | undefined,
    tree: 0,
  }
}

function charge(shared: Caller['budget'], value: Json) {
  const json = JSON.stringify(value)
  const bytes = /\P{ASCII}/u.test(json) ? encoder.encode(json).length : json.length
  if (bytes > shared.charges.bytes) return false
  shared.charges.bytes -= bytes
  return true
}

function reserve(shared: Caller['budget'], input: Json) {
  if (!shared.charges.calls || !charge(shared, input)) return false
  shared.charges.calls--
  return true
}

function guestFiles(fs: Files, method: keyof Files, input: Json) {
  if (!input || typeof input !== 'object' || Array.isArray(input))
    throw new HostError('unsupported')
  const args = input as Record<string, Json>
  const { file, path, data, dest, encoding } = args
  if (method === 'edit') {
    const { file, ...options } = args
    return fs.edit(file as WholeFile, options as Parameters<Files['edit']>[1])
  }
  if (method === 'writeText' && file && path === undefined)
    return fs.writeText(file as WholeFile, args.text as string)
  if (typeof path !== 'string') throw new HostError('unsupported')
  switch (method) {
    case 'readText':
      return fs.readText(path, args)
    case 'writeText':
      return fs.writeText(path, args.text as string)
    case 'readFile': {
      // Match the Rust and Zig guest routes: an optional byte range, then the encoding.
      const text = encoding === 'utf8' || encoding === 'utf-8'
      if (!text && encoding !== undefined && encoding !== 'buffer')
        throw new HostError('unsupported')
      const range = args.range as { offset?: Json; length?: Json } | undefined
      if (
        range !== undefined &&
        (!range ||
          typeof range !== 'object' ||
          !Number.isSafeInteger(range.offset) ||
          (range.offset as number) < 0 ||
          !Number.isSafeInteger(range.length))
      )
        throw new HostError('unsupported')
      const options = range && {
        range: { length: range.length as number, offset: BigInt(range.offset as number) },
      }
      return fs
        .readFile(path, options)
        .then((bytes) =>
          text ? new TextDecoder(undefined, { ignoreBOM: true }).decode(bytes) : [...bytes],
        )
    }
    case 'appendFile':
    case 'writeFile': {
      if (
        typeof data !== 'string' &&
        (!Array.isArray(data) ||
          data.some((value) => !Number.isInteger(value) || value < 0 || value > 255))
      )
        throw new HostError('unsupported')
      const bytes = typeof data === 'string' ? data : new Uint8Array(data)
      // Node's flags select the operation, as in the Rust and Zig guest routes.
      const flag = args.flag ?? (method === 'appendFile' ? 'a' : 'w')
      const mode = args.mode ?? 'upsert'
      if (mode !== 'create' && mode !== 'replace' && mode !== 'upsert')
        throw new HostError('unsupported')
      if (flag === 'a' || flag === 'a+') return fs.appendFile(path, bytes).then(() => null)
      const exclusive = flag === 'wx' || flag === 'wx+' || flag === 'ax' || flag === 'ax+'
      if (!exclusive && flag !== 'w' && flag !== 'w+') throw new HostError('unsupported')
      const write = (() => {
        if (exclusive) return fs.writeFile(path, bytes, { mode: 'create' })
        if (mode === 'upsert') return fs.writeFile(path, bytes)
        return fs.writeFile(path, bytes, { mode })
      })()
      return write.then((result) => {
        if (result.status === 'conflict') throw new HostError('already-exists')
        return null
      })
    }
    case 'rename':
    case 'link':
    case 'cp':
    case 'copyFile': {
      if (typeof dest !== 'string') throw new HostError('unsupported')
      if (method === 'rename' || method === 'link') return fs[method](path, dest)
      return fs[method](path, dest, args)
    }
    case 'chmod':
      return fs.chmod(path, args.mode as number)
    case 'chown':
      return fs.chown(path, args.uid as number, args.gid as number)
    case 'lutimes':
    case 'utimes':
      // Guests send Node's numeric seconds, as the Rust and Zig guest routes read them.
      return fs[method](path, args.atime as number, args.mtime as number)
    case 'symlink':
      if (typeof args.target !== 'string') throw new HostError('unsupported')
      return fs.symlink(args.target, path)
    case 'truncate':
      return fs.truncate(path, args.length as number)
    case 'readdir':
    case 'mkdir':
    case 'rm':
      return fs[method](path, args)
    default:
      return fs[method](path)
  }
}

function bindings(machine: Machine, grants: Grants) {
  const files = grants.fs ? grants.files : undefined
  // Guests reach JavaScript, not the shell, through `sandbox`.
  const js = grants.capabilities.languages.filter((name) => name === 'js')
  const names = [...js, ...grants.capabilities.tools]
  // Synchronous actions take only their input, since the guest cannot wait for a scope.
  const tools: Record<string, Readonly<Record<string, (input: Json) => unknown>>> = {}
  for (const tool of machine.tools)
    if (tool.sync && grants.capabilities.tools.includes(tool.name))
      tools[tool.name] = tool.actions as Policy.Tools[string]
  const { env } = grants
  if (files) names.push('fs')
  const fs: Policy.Workspace = files
    ? { ...files.permissions, provider: files.provider }
    : {
        provider() {
          throw new HostError('denied')
        },
      }
  return { names, fs, cwd: files?.cwd ?? '/work', env, tools }
}

type Methods = Record<string, Record<string, (input?: Json) => Promise<Json>>>

// Only a top-level invocation owns a new budget. A retained handle expires with its action.
function bindAction(machine: Machine, grants: Grants, name: string, handler: Handler) {
  return async (input: Json = null, parent?: Caller) => {
    if (machine.controller.signal.aborted || grants.revoked?.aborted) throw new HostError('closed')
    if (name !== 'fs' && !grants.capabilities.tools.includes(name)) throw new HostError('denied')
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
    const id = ++shared.charges.id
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
          return (scoped = {
            ...actions(machine, grants, child),
            js: javascript(machine, grants, child),
          } as Invocation['sandbox'])
        },
      })
      if (caller.signal.aborted || grants.revoked?.aborted) throw new HostError('closed')
      if (!charge(shared, value)) throw new HostError('limit')
      return value
    } finally {
      machine.active--
      expired = true
      lifetime?.abort()
      if (!parent) shared.release?.()
    }
  }
}

function actions(machine: Machine, grants: Grants, parent?: Caller) {
  const result: Methods = {}
  for (const { name, actions: handlers } of machine.tools) {
    const methods: Methods[string] = {}
    result[name] = methods
    for (const [key, handler] of Object.entries(handlers)) {
      const invoke = bindAction(machine, grants, name, handler)
      methods[key] = (input) => invoke(input, parent)
    }
  }
  if (parent && grants.files) {
    const methods = grants.files.during(parent.signal)
    const fs = Object.fromEntries(
      Object.entries(methods).map(([name, action]) => [
        name,
        async (...args: never[]) => {
          if (parent.signal.aborted) throw new HostError('closed')
          if (!grants.fs) throw new HostError('denied')
          if (parent.depth >= 16 || !parent.budget.charges.calls) throw new HostError('limit')
          parent.budget.charges.calls--
          return (action as (...args: never[]) => Promise<unknown>)(...args)
        },
      ]),
    ) as Files
    return { ...result, fs }
  }
  return result
}

function routes(
  machine: Machine,
  grants: Grants,
  caller?: Pick<Caller, 'budget' | 'depth'>,
): Driver.Batch {
  if (!grants.capabilities.languages.includes('js')) throw new HostError('denied')
  const handlers: Record<string, ActionHandler> = {}
  const shared = budget(caller?.budget.charges)
  const depth = caller?.depth ?? 0
  function register(name: string, key: string, handler: Handler) {
    const invoke = bindAction(machine, grants, name, handler)
    handlers[`${name}.${key}`] = (input, context) =>
      invoke(input, { budget: shared, depth, reserved: true, signal: context.signal })
  }
  for (const { name, actions } of machine.tools) {
    if (!grants.capabilities.tools.includes(name)) continue
    for (const [key, handler] of Object.entries(actions)) register(name, key, handler)
  }
  const named = shared.charges.journal
  const record = machine.journal &&
    named && { journal: machine.journal, next: () => named.next++, run: named.run }
  if (machine.network && grants.capabilities.tools.includes('net'))
    handlers['net.fetch'] = Policy.network(grants.net, machine.network, record || undefined)
  handlers['js.exec'] = (input, context) => {
    const request = guestRequest(input)
    const parent = { budget: shared, depth, reserved: true, signal: context.signal }
    // Forward the child's messages to the run that dispatched it, in emission order.
    const onEvent = (event: Cell.CellEvent) => {
      if (event.type === 'message') shared.notify?.(event)
    }
    const bytes = Engine.guestBytes(request.bytes)
    return javascript(machine, grants, parent).exec(request.source, {
      ...request.options,
      ...(bytes && { bytes }),
      onEvent,
    })
  }
  return {
    admit(call) {
      // Every run fires timers. Only a session observes unknown tool rejections in the guest.
      if (call.type === 'timer') return undefined
      const files = grants.files
      if (
        files &&
        grants.fs &&
        call.name.startsWith('fs.') &&
        !Object.hasOwn(handlers, call.name)
      ) {
        const method = call.name.slice(3) as keyof Files
        if (Object.hasOwn(files.fs, method))
          register(
            'fs',
            method,
            async (input, context) =>
              (await guestFiles(files.during(context.signal), method, input)) ?? null,
          )
      }
      if (caller && !Object.hasOwn(handlers, call.name)) return 'denied'
      if (call.name === 'js.exec') {
        try {
          const child = restrict(grants, guestRequest(call.input).options)
          if (!child.capabilities.languages.includes('js')) return 'denied'
        } catch (error) {
          if (!(error instanceof HostError)) throw error
          return error.code === 'denied' ? 'denied' : 'invalid'
        }
      }
      if (depth >= 16 || !reserve(shared, call.input)) return 'operations'
      return undefined
    },
    routes: handlers,
    shared,
  }
}

function guestRequest(input: Json) {
  if (
    !input ||
    typeof input !== 'object' ||
    !('source' in input) ||
    typeof input.source !== 'string'
  )
    throw new HostError('unsupported')
  keys(input, ['bytes', 'context', 'limits', 'source', 'tools'])
  const { bytes, source, ...options } = input
  // Restrict validates the grants, and the handler decodes the base64 handles.
  return { bytes, source, options: options as Exec }
}

function javascript(machine: Machine, grants: Grants, parent?: Caller): Namespaces['js'] {
  return {
    async exec(source, options = {}) {
      if (machine.controller.signal.aborted || grants.revoked?.aborted || parent?.signal.aborted)
        throw new HostError('closed')
      keys(options, ['bytes', 'context', 'id', 'limits', 'onEvent', 'tools', 'signal'])
      // Only the owner's views name a run. A name without a store would journal nothing.
      if (options.id !== undefined && (parent || !machine.journal || !Journal.valid(options.id)))
        throw new HostError('unsupported')
      if (
        typeof source !== 'string' ||
        'source' in options ||
        (options.signal !== undefined && !(options.signal instanceof AbortSignal)) ||
        (options.onEvent !== undefined && typeof options.onEvent !== 'function')
      )
        throw new HostError('unsupported')
      const inputs = Engine.inputs(options)
      const next = restrict(grants, options)
      if (!next.capabilities.languages.includes('js')) throw new HostError('denied')
      const engine = machine.engine
      if (!engine) throw new HostError('closed')
      const shared = parent?.budget ?? budget()
      if (options.id !== undefined) shared.charges.journal = { next: 0, run: options.id }
      const depth = parent ? parent.depth + 1 : 0
      if (parent) {
        const { bytes: _bytes, onEvent: _onEvent, signal: _signal, ...rest } = options
        // The guest wire carries no callbacks. Charge the context and the base64 it would carry.
        const input = inputs.bytes === undefined ? rest : { ...rest, bytes: inputs.bytes }
        if (depth > 16 || (!parent.reserved && !reserve(shared, { ...input, source })))
          throw new HostError('limit')
        // Direct host actions have no suspended cell to lend a tree.
        if (!shared.tree) Object.assign(shared, engine.tree(grants.limits))
      }
      const result = await exec(machine, {
        ...next,
        inputs,
        onEvent: options.onEvent,
        source,
        signal: options.signal,
        caller: { budget: shared, depth, signal: parent?.signal ?? machine.controller.signal },
      })
      if (parent && result.status !== 'cancelled' && !charge(shared, result))
        throw new HostError('limit')
      return result
    },
  }
}

// Custom tools keep their registration order. A schema without JSON Schema accepts any input.
async function declarations(machine: Machine, grants: Grants) {
  const { languages, tools } = grants.capabilities
  const document = {
    fs: grants.fs,
    js: languages.includes('js'),
    net: tools.includes('net') ? grants.net : null,
    tools: machine.tools
      .filter((tool) => tools.includes(tool.name))
      .map((tool) => ({
        actions: Object.entries(tool.actions).map(([name, { description, input }]) => {
          const schema =
            input && (input['~standard'].jsonSchema?.input({ target: 'draft-2020-12' }) ?? {})
          return { description, name, schema: schema && JSON.stringify(schema) }
        }),
        name: tool.name,
        sync: !!tool.sync,
      })),
  }
  const Declarations = await import('./internal/Declarations.js')
  machine.declarations ??= Declarations.compile()
  return Declarations.write(await machine.declarations, document)
}

function view(machine: Machine, grants: Grants): Installed {
  const files = grants.fs && grants.files
  return {
    ...actions(machine, grants),
    capabilities: Object.freeze({
      ...grants.capabilities,
      env: Object.freeze(Object.keys(grants.env)),
      limits: Object.freeze(grants.limits),
      net: grants.net,
      ...(files && { cwd: files.cwd, permissions: files.permissions }),
    }),
    declarations: () => declarations(machine, grants),
    ...(machine.files && grants.files && { fs: grants.files.fs }),
    ...(machine.engine && { js: javascript(machine, grants) }),
    ...(machine.shell && { sh: shell(machine, grants) }),
    scope(options) {
      if (machine.controller.signal.aborted || grants.revoked?.aborted)
        throw new HostError('closed')
      keys(
        options,
        grants.files
          ? ['cwd', 'limits', 'permissions', 'tools']
          : ['limits', 'permissions', 'tools'],
      )
      if (!grants.files && options.permissions) keys(options.permissions, ['env', 'net'])
      const next = restrict(grants, options)
      const controller = new AbortController()
      next.revoked = grants.revoked
        ? AbortSignal.any([grants.revoked, controller.signal])
        : controller.signal
      if (grants.files) {
        const files = grants.files.scope(options, next.revoked)
        next.files = next.fs
          ? files
          : files.scope({ permissions: { read: [], write: [] } }, next.revoked)
      }
      return { ...view(machine, next), revoke: () => controller.abort() }
    },
  }
}

function shell(machine: Machine, grants: Grants): ShellTypes.Shell {
  return {
    async exec(source) {
      if (machine.controller.signal.aborted || grants.revoked?.aborted)
        throw new HostError('closed')
      if (!grants.capabilities.languages.includes('sh')) throw new HostError('denied')
      if (typeof source !== 'string') throw new HostError('invalid-text')
      return grants.files!.script({
        files: grants.fs,
        fuel: grants.limits.fuel,
        memoryBytes: grants.limits.memoryBytes,
        source,
      })
    },
  }
}

async function exec(
  machine: Machine,
  options: Grants & {
    caller: Caller
    inputs: ReturnType<typeof Engine.inputs>
    onEvent: Exec['onEvent']
    source: string
    signal: AbortSignal | undefined
  },
): Promise<Result> {
  const { engine } = machine
  const { caller, limits, source } = options
  if (!engine) throw new HostError('closed')
  const batch = routes(machine, options, caller)
  const owner = caller.signal
  const scope = options.revoked ? AbortSignal.any([owner, options.revoked]) : owner
  const signal = options.signal ? AbortSignal.any([scope, options.signal]) : scope
  return Driver.run(
    () =>
      engine.isolated({
        ...limits,
        bindings: bindings(machine, options),
        inputs: options.inputs,
        source,
        shared: batch.shared,
        parent: caller.budget.tree,
      }),
    { ...batch, ...(options.onEvent && { onEvent: options.onEvent }), signal },
  )
}

/**
 * Install JavaScript and private files. Explicit registrations replace matching defaults.
 * Unsupported options and invalid limits throw `HostError` before execution.
 * @example
 * ```ts
 * // Give JavaScript one price lookup.
 * import { Sandbox } from 'zembed'
 * import { tool } from 'zembed/tools'
 *
 * await using sandbox = await Sandbox.create({
 *   tools: [tool({ name: 'market', actions: { price: () => 21 } })],
 * })
 * await sandbox.js.exec('text(2 * await sandbox.market.price())')
 * ```
 */
export function create<const P extends Tools = readonly []>(
  options?: create.Options<P>,
): Promise<Sandbox<Default | Selected<P>, Extract<P[number], Tool>>>
export function create(options: create.Options = {}) {
  return install(options, true)
}

/**
 * Install only explicit tools. The `zembed/lite` entry exports this as `Sandbox.create`.
 * @example
 * ```ts
 * // Open a private volume without loading JavaScript.
 * import { Sandbox } from 'zembed/lite'
 * import { fs } from 'zembed/tools'
 * await using sandbox = await Sandbox.create({ tools: [fs()] })
 * ```
 */
export function createLite(options?: createLite.Options<readonly []>): Promise<Sandbox<never>>
export function createLite<const P extends Tools>(
  options: createLite.Options<P>,
): Promise<Sandbox<Selected<P>, Extract<P[number], Tool>>>
export function createLite(options: create.Options = {}) {
  return install(options, false)
}

/** Explicit registration options. */
export declare namespace createLite {
  /** File options require a filesystem registration. */
  type Options<P extends Tools = Tools> = Pick<create.Options, 'clock' | 'limits' | 'random'> &
    (P extends readonly [] ? { tools?: P } : { tools: P & Valid<P> }) &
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
 * await next.fs.readText('log')
 * ```
 */
export function restore<const P extends Tools = readonly []>(
  options: restore.Options<P>,
): Promise<Sandbox<Default | Selected<P>, Extract<P[number], Tool>>>
export function restore(options: restore.Options) {
  return install(options, true, true)
}

/** Restore never seeds files or creates a missing sandbox. */
export declare namespace restore {
  /** Use the same grants and initial directory as at creation. */
  type Options<P extends Tools = Tools> = Omit<create.Options<P>, 'files'> & { store: Store }
}

/**
 * Claim an existing sandbox with an explicit filesystem registration.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed/lite'
 * import { fs } from 'zembed/tools'
 * import { memory } from 'zembed/stores'
 * const store = memory()
 * await using sandbox = await Sandbox.create({ tools: [fs()], store })
 * await using next = await Sandbox.restore({ tools: [fs()], store })
 * ```
 */
export function restoreLite<const P extends Tools>(
  options: restore.Options<P> & { tools: 'fs' extends Selected<P> ? P : never },
): Promise<Sandbox<Selected<P>, Extract<P[number], Tool>>>
export function restoreLite(options: restore.Options) {
  return install(options, false, true)
}

async function install(options: create.Options, includeDefaults: boolean, claim = false) {
  keys(options, [
    'clock',
    'cwd',
    'env',
    'files',
    'id',
    'limits',
    'permissions',
    'random',
    'tools',
    'store',
  ])
  const sources = journal(options)
  const { store, id = store ? 'default' : undefined } = options
  if (
    (claim && options.files !== undefined) ||
    (!store && (claim || 'id' in options || 'store' in options))
  )
    throw new HostError('unsupported')
  const { tools = [] } = options
  if (!Array.isArray(tools)) throw new HostError('unsupported')
  let js = tools.find((p): p is JavaScript => p?.name === 'js')
  let fs = tools.find((p): p is Filesystem => p?.name === 'fs')
  const net = tools.find((p): p is Network => p?.name === 'net')
  const sh = tools.find((p): p is Shell => p?.name === 'sh')
  const custom = capture(tools)
  const counted = Number(!!fs) + Number(!!js) + Number(!!net) + Number(!!sh) + custom.length
  if (counted !== tools.length) throw new HostError('unsupported')
  if (sh) keys(sh, ['name'])
  // A stored volume publishes each commit through its owner, which a script would bypass.
  if (sh && store) throw new HostError('unsupported')
  if (net) keys(net, ['name', 'transport'])
  if (net && typeof net.transport !== 'function') throw new HostError('unsupported')
  const allowed = hosts(options.permissions?.net)
  // A grant without a transport could never send, so it is a configuration error.
  if (allowed.length && !net) throw new HostError('unsupported')
  if (includeDefaults) {
    js ??= { cells: {}, name: 'js' }
    fs ??= { name: 'fs' }
  }
  if (js) keys(js, ['cells', 'name'])
  if (fs) keys(fs, sh ? ['backend', 'name', 'root'] : ['backend', 'module', 'name', 'root'])
  else {
    keys(options, ['clock', 'env', 'limits', 'permissions', 'random', 'tools'])
    if (options.permissions) keys(options.permissions, ['net'])
  }
  const grants = restrict(
    {
      capabilities: Object.freeze({
        tools: Object.freeze([...custom.map((p) => p.name), ...(net ? ['net'] : [])]),
        languages: Object.freeze([
          ...(js ? (['js'] as const) : []),
          ...(sh ? (['sh'] as const) : []),
        ]),
      }),
      env: environment(options.env),
      fs: !!fs,
      net: allowed,
      limits: { fuel: 10_000_000_000, memoryBytes: 64 << 20 },
    },
    options.limits === undefined ? {} : { limits: options.limits },
  )
  const machine: Machine = {
    files: !!fs,
    shell: !!sh,
    active: 0,
    controller: new AbortController(),
    engine: undefined,
    journal: store && id !== undefined ? Journal.open(store, id) : undefined,
    network: net?.transport,
    tools: custom,
  }
  // Snapshot grants and seed bytes before either tool can suspend creation.
  const input =
    (fs || sh) &&
    structuredClone({
      ...options,
      clock: undefined,
      env: undefined,
      random: undefined,
      tools: undefined,
      store: undefined,
    })
  if (js) machine.engine = await openEngine(machine, js, grants, sources)
  const volume =
    input &&
    (await (
      await import('./internal/Files.js')
    ).create({
      ...input,
      ...fs,
      clock: sources.clock?.wall,
      claim,
      id,
      shell: !!sh,
      store,
    }))
  // Without fs the shell keeps its utilities and names no file.
  if (volume)
    grants.files = fs
      ? volume.view
      : volume.view.scope({ permissions: { read: [], write: [] } }, machine.controller.signal)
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

// Validate sources before creation, so a bad callback never reaches a guest.
function journal(options: Sources): Sources {
  const { clock, random } = options
  const fn = (value: unknown) => typeof value === 'function'
  if (clock !== undefined && (!clock || !fn(clock.wall) || !fn(clock.monotonic)))
    throw new HostError('unsupported')
  if (
    random !== undefined &&
    (!random || !fn(random.bytes) || (random.number !== undefined && !fn(random.number)))
  )
    throw new HostError('unsupported')
  return { ...(clock && { clock }), ...(random && { random }) }
}

async function openEngine(machine: Machine, js: JavaScript, grants: Grants, sources: Sources) {
  const defaults = Policy.defaults({
    ...js.cells,
    ...sources,
    bindings: () => bindings(machine, grants),
    signal: machine.controller.signal,
    routes(options) {
      const next = options.tools ? restrict(grants, { tools: options.tools }) : { ...grants }
      const { maxChecks, memoryBytes } = options.limits ?? {}
      next.limits = {
        fuel: maxChecks ? (maxChecks + 1) * 10_000 : grants.limits.fuel,
        memoryBytes: memoryBytes ?? grants.limits.memoryBytes,
      }
      return routes(machine, next)
    },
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
    spawn: (source, options) => active().spawn(source, options),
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

function hosts(input: readonly string[] = []): readonly string[] {
  if (!Array.isArray(input)) throw new HostError('unsupported')
  if (input.some((host) => typeof host !== 'string' || !/^[a-z0-9.-]+$/.test(host)))
    throw new HostError('unsupported')
  return Object.freeze([...new Set(input)])
}

function environment(input: create.Options['env'] = {}): Grants['env'] {
  if (!input || typeof input !== 'object' || Array.isArray(input))
    throw new HostError('unsupported')
  const entries = Object.entries(input)
  for (const [name, value] of entries) {
    if (!name || /[=\0]/.test(name) || typeof value !== 'string' || value.includes('\0'))
      throw new HostError('unsupported')
  }
  return Object.freeze(Object.fromEntries(entries))
}

/** Time and randomness for every run. Omit both to read the host's clocks and entropy. */
type Sources = {
  /** Replace `Date` and `performance.now()`, for example with a replay journal, in milliseconds. */
  clock?: { monotonic: () => number; wall: () => number } | undefined
  /**
   * Replace `Math.random()` with numbers in [0, 1) and `crypto` with bytes. Without `number`,
   * each number draws 53 bits from `bytes`.
   */
  random?:
    | { bytes: (length: number) => Uint8Array; number?: (() => number) | undefined }
    | undefined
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
  /** Register each tool at most once. */
  type Options<P extends Tools = Tools> = FileOptions &
    Sources & {
      /**
       * Variables that Node runs read from `process.env`. The host's environment never leaks in.
       * @default {}
       */
      env?: Readonly<Record<string, string>>
      /** Set ceilings for every run on this sandbox. */
      limits?: Limits
      /** Replace matching defaults and grant registered host calls. @default [] */
      tools?: P & Valid<P>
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
    | 'is-directory'
    | 'limit'
    | 'loop'
    | 'mismatch'
    | 'not-directory'
    | 'not-empty'
    | 'not-found'
    | 'ownership-lost'
    | 'retired'
    | 'storage'
    | 'syntax'
    | 'uncertain'
    | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Sandbox.HostError'

  constructor(code: HostError['code']) {
    super(code)
    this.code = code
  }
}
