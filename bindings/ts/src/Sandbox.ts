/// <reference lib="esnext.disposable" preserve="true" />
/**
 * Scope private files, JavaScript runs, manual cells and sessions to one owner. Each sandbox
 * runs on one instance of the sandbox core's wasm module, which owns every rule.
 * @module
 */
import type * as Cell from './Cell.js'
import type { Cells, Json } from './Cell.js'
import type {
  Applied,
  Backend,
  Bytes,
  Changes,
  Entry,
  Files,
  Permissions,
  Repository,
  Stat,
  WholeFile,
} from './Files.js'
import * as Abi from './internal/Abi.js'
import * as Core from './internal/Core.js'
import * as External from './internal/External.js'
import * as Errors from './Errors.js'
import type * as Live from './Live.js'
import type * as PythonTypes from './Python.js'
import type * as ShellTypes from './Shell.js'
import type {
  Definition,
  Filesystem,
  Invocation,
  JavaScript,
  Network,
  Python,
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
  /** Interpreters this view can run. Guests call them as `tools.sh.exec` and `tools.py.exec`. */
  readonly languages: readonly ('js' | 'sh' | 'py')[]
}

/** Options for a fresh JavaScript module. */
export type Exec = Omit<Scope, 'cwd' | 'permissions'> &
  Pick<Cell.spawn.Options, 'bytes' | 'context'> & {
    /**
     * Name this run. Every operation ID of its calls starts with it. On a sandbox with a store,
     * each `fetch` hop is saved under the name, the order of the run's `fetch` calls and the
     * hop. A rerun with the same name returns saved replies. A hop sent without a saved reply
     * refuses as `Uncertain` and never goes out again. Defaults to 16 random hex digits, or to
     * an ID under the calling action's `operationId`.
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
   * A sandbox grants at most 10,000,000,000.
   * @default 100000000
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
  /** The network receipts of named runs. Each call throws `unsupported` without a store. */
  readonly net: Net
} & Pick<
    { readonly js: Cells; readonly py: PythonTypes.Python; readonly sh: ShellTypes.Shell },
    Extract<name, 'js' | 'py' | 'sh'>
  >

/**
 * The owner's network receipts. A hop is claimed before it leaves and saved when its reply
 * lands, so a rerun of a named run never sends it twice. A hop whose owner died between the
 * two stays uncertain until the host settles it from the provider's own records.
 */
export type Net = {
  /**
   * List the hops whose reply an owner lost before a newer owner took over. The live owner's
   * own claims are absent, since they may still finish.
   * @example
   * ```ts
   * // List what an earlier owner left unsettled.
   * import { Sandbox } from 'zembed'
   * import { memory } from 'zembed/stores'
   * import { network } from 'zembed/tools'
   *
   * const store = memory()
   * await (await Sandbox.create({ store, tools: [network({ transport: fetch })] })).close()
   * await using sandbox = await Sandbox.restore({ store, tools: [network({ transport: fetch })] })
   * console.log(await sandbox.net.uncertain()) // []
   * ```
   */
  uncertain(): Promise<readonly Net.Uncertain[]>
  /**
   * Settle one uncertain hop: pass the provider's reply, or `null` when the request never
   * reached it, so the next run may send it. Throws `not-found` for an unknown hop,
   * `already-exists` for a settled one and `denied` for a hop this owner claimed.
   * @example
   * ```ts
   * // Save the reply the provider recorded for a lost hop.
   * import { Sandbox } from 'zembed'
   * import { memory } from 'zembed/stores'
   * import { network } from 'zembed/tools'
   *
   * const store = memory()
   * await using sandbox = await Sandbox.create({ store, tools: [network({ transport: fetch })] })
   * for (const hop of await sandbox.net.uncertain())
   *   await sandbox.net.reconcile(hop.id, { body: '21', status: 200 })
   * ```
   */
  reconcile(id: string, reply: Net.Reply | null): Promise<void>
}

/** Network receipt types. */
export declare namespace Net {
  /** A hop whose reply an earlier owner lost. */
  type Uncertain = {
    /** The generation of the owner that claimed it. Each takeover raises it by one. */
    readonly generation: number
    /** The fetch call's hop: 0 for the request, then one per redirect. */
    readonly hop?: number
    /** The stable effect ID: hex SHA-256 of the run name, fetch call and hop. */
    readonly id: string
    /** The run name. Receipts an older SDK wrote lack it and the fields below. */
    readonly run?: string
    /** The fetch call's position in the run, from 0. */
    readonly sequence?: number
    /** The URL of the hop. */
    readonly url?: string
  }
  /** A provider's reply. A redirect carries its location. */
  type Reply = {
    /** At most 1 MiB. @default '' */
    body?: Uint8Array | string
    location?: string
    status: number
  }
}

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
type Name = Default | 'sh' | 'py'
type Tools = readonly (Filesystem | JavaScript | Network | Python | Shell | Tool)[]
type Valid<P extends Tools> =
  Extract<P[number], Network | Python | Shell | Tool> extends never ? Builtins : Tools
type Selected<P extends Tools> = Extract<
  P[number],
  Filesystem | JavaScript | Python | Shell
>['name']
type Namespaces = {
  /** Private files without a JavaScript interpreter. */
  readonly fs: Files
  /** Each call starts with fresh globals and reads the sandbox's clock and random sources. */
  readonly js: {
    /** Reject invalid requests before dispatch. Guest failures return receipts. */
    exec(source: string, options?: Exec): Promise<Result>
  }
  /** Python on the view's private files. */
  readonly py: Pick<PythonTypes.Python, 'exec'>
  /** Shell scripts on the view's private files. */
  readonly sh: Pick<ShellTypes.Shell, 'exec' | 'inspect'>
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

/** One sandbox: its core instance, its store and the host's handlers. */
type Machine = {
  readonly core: Core.Instance
  controller: AbortController
  /** Wakes each driver, so a close or revocation ends its run at the next step. */
  drivers: Set<() => void>
  /** The machine id and its journal, whose heads the store refreshes before each call. */
  heads: readonly string[]
  readonly store: External.Driver | undefined
  /** The answers fs backends still owe, which a file call that pended waits on. */
  readonly loads: Loads
  tools: readonly Captured[]
  /** The installed namespaces. A scope that drops one still lists it and refuses its calls. */
  files: boolean
  js: boolean
  python: boolean
  shell: boolean
  transport: Network['transport'] | undefined
}

/** A view's handle in the core, with the signal its revocation aborts. */
type Handle = {
  machine: Machine
  raw: number
  /** Aborts on revocation of this view or an ancestor, and on close. */
  signal: AbortSignal
  /** The view's ceilings, which a run can only lower. */
  limits(): Required<Limits>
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

// The core checks names, reserved words, empty tools and duplicates. Only JavaScript values
// that cannot cross as JSON fail here.
function capture(tools: Tools) {
  const result: Captured[] = []
  for (const item of tools) {
    if (!item || typeof item !== 'object') throw new HostError('unsupported')
    if (['fs', 'js', 'net', 'py', 'sh'].includes(item.name)) continue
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
    if (item.sync !== undefined && typeof item.sync !== 'boolean')
      throw new HostError('unsupported')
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

// Statuses that name a cell's host failure keep the `Errors.HostError` codes.
const cellCodes: readonly string[] = [
  'busy',
  'diverged',
  'invalid-image',
  'invalid-json',
  'invalid-locale',
  'invalid-report',
  'invalid-snapshot',
  'not-paused',
  'out-of-memory',
  'report-limit',
  'session-unavailable',
  'stale-snapshot',
  'timer-limit',
  'unanswered',
  'unknown-call',
]

// The message of each cell failure.
const messages: Readonly<Record<string, string>> = {
  busy: 'The runtime or session is busy.',
  closed: 'Cell is closed.',
  diverged: 'A synchronous tool call differs from its answer.',
  'invalid-image': 'The image does not match this module.',
  'invalid-json': 'Expected a JSON value.',
  'invalid-limit': 'Invalid cell limit.',
  'invalid-locale': 'A locale file is damaged, names another tag or repeats one.',
  'invalid-policy': 'Invalid cell policy.',
  'invalid-report': 'Invalid cell report.',
  'invalid-snapshot': 'Invalid cell snapshot.',
  'not-paused': 'Cell is not paused.',
  'out-of-memory': 'Cannot open the cell.',
  'report-limit': 'Report exceeds 16 MiB.',
  'session-unavailable': 'Restore a checkpoint.',
  'stale-snapshot': 'The build, image, workspace, grants or locales changed.',
  'timer-limit': 'Invalid timer delay.',
  unanswered: 'Answer a pending call before the next pass.',
  'unknown-call': 'No such pending call.',
}

function cellError(code: Errors.Code) {
  return new Errors.HostError(code, messages[code] ?? code)
}

/**
 * The error of a C ABI status. A cell call reports `closed` and `limit` as a cell's host
 * failures. A sandbox call reports malformed JSON as `unsupported` and exhausted memory as
 * `limit`.
 */
function failure(status: number, cell = false): Error {
  const reason = Abi.incompatibilities[status as keyof typeof Abi.incompatibilities]
  if (reason) return new Errors.IncompatibleError(reason)
  const name = Abi.statuses[status] ?? 'other'
  if (cell && name === 'limit') return cellError('invalid-limit')
  if (!cell && name === 'invalid-json') return new HostError('unsupported')
  if (!cell && name === 'out-of-memory') return new HostError('limit')
  if (cellCodes.includes(name) || (cell && name === 'closed')) return cellError(name as Errors.Code)
  if (name === 'capability-denied') return new HostError('denied')
  if (name === 'exists') return new HostError('already-exists')
  if (name === 'failed' || name === 'limited' || name === 'canceled' || name === 'other')
    return new HostError('unsupported')
  return new HostError(name as HostError['code'])
}

function check(status: number, cell = false) {
  if (status) throw failure(status, cell)
}

/** Checks ceilings against `base`. A scope or run can only lower them. */
function ceiling(limits: Limits | undefined, base: Required<Limits>) {
  if (limits === undefined) return {}
  keys(limits, ['fuel', 'memoryBytes'])
  const { fuel = base.fuel, memoryBytes = base.memoryBytes } = limits
  if (
    !Number.isSafeInteger(fuel) ||
    fuel <= 0 ||
    fuel > base.fuel ||
    !Number.isSafeInteger(memoryBytes) ||
    memoryBytes < Abi.bounds.minMemoryBytes ||
    memoryBytes > base.memoryBytes
  )
    throw new HostError('limit')
  return limits
}

/** Checks a cell's limits before the core reads them as unsigned integers. */
function cellLimits(limits: Cell.Limits | undefined) {
  if (limits === undefined) return {}
  policy(limits, ['maxChecks', 'memoryBytes', 'slice'])
  for (const value of Object.values(limits))
    if (value !== undefined && (!Number.isSafeInteger(value) || value < 0 || value > 0xffffffff))
      throw cellError('invalid-limit')
  return limits
}

/** Checks that a cell's context crosses as JSON. */
function context(value: Json | undefined) {
  if (value !== undefined && JSON.stringify(value) === undefined) throw cellError('invalid-json')
  return value
}

/** Checks a list of names: strings, each once and none empty. */
function names(input: unknown) {
  if (input === undefined) return
  if (
    !Array.isArray(input) ||
    input.some((name) => typeof name !== 'string' || !name) ||
    new Set(input).size !== input.length
  )
    throw new HostError('unsupported')
}

function base64(bytes: Uint8Array) {
  // The native encoder seeds 13 MB of files in a third of the time the string copies take.
  if (typeof bytes.toBase64 === 'function') return bytes.toBase64()
  let text = ''
  for (let at = 0; at < bytes.length; at += 32768)
    text += String.fromCharCode(...bytes.subarray(at, at + 32768))
  return btoa(text)
}

function handles(
  bytes: Readonly<Record<string, Uint8Array>> | undefined,
  refuse: () => Error = () => new HostError('unsupported'),
) {
  if (bytes === undefined) return undefined
  if (!bytes || typeof bytes !== 'object' || Array.isArray(bytes)) throw refuse()
  const result: Record<string, string> = {}
  for (const [name, data] of Object.entries(bytes)) {
    if (!(data instanceof Uint8Array)) throw refuse()
    result[name] = base64(data)
  }
  return result
}

function decode(bytes: Uint8Array): Json {
  return JSON.parse(new TextDecoder().decode(bytes)) as Json
}

/**
 * Runs one core call. With a store, the call waits its turn, reads the current heads first and
 * sends its commits before it returns.
 */
async function call<T>(machine: Machine, run: () => T): Promise<T> {
  const { store } = machine
  if (!store) return run()
  return store.serial(async () => {
    await store.refresh(...machine.heads)
    try {
      return run()
    } finally {
      await store.flush()
    }
  })
}

function jobOf(handle: Handle, run: (out: number) => number, cell = false) {
  const { core } = handle.machine
  const { handle: job, status } = core.handle(run)
  if (cell) handle.machine.store?.defer()
  if (status && Abi.statuses[status] === 'stale-snapshot') throw stale(handle)
  check(status, cell)
  return job
}

/** A restore's `stale-snapshot`, whose message names a locale refusal when the core reports one. */
function stale(handle: Handle) {
  const { core } = handle.machine
  const { bytes } = core.buffer((out) => core.exports.zembed_sandbox_refusal(handle.raw, out))
  const reason = new TextDecoder().decode(bytes)
  return reason ? new Errors.HostError('stale-snapshot', reason) : cellError('stale-snapshot')
}

const cancelled: Result = Object.freeze({
  logs: Object.freeze([]),
  output: Object.freeze([]),
  status: 'cancelled',
  stored: Object.freeze({}),
}) as Result

type Stop = { done: Json } | { idle: Json }

/**
 * Drives one job by step and settle. The core runs what it can, and each work item runs here
 * until its reply settles its token (specs/core/006-host-abi). Aborting `signal` stops the run.
 */
async function drive(
  handle: Handle,
  job: number,
  options: {
    idle?: boolean
    onEvent?: ((event: Cell.CellEvent) => void) | undefined
    signal?: AbortSignal | undefined
    thrown?: (error: unknown) => void
  },
): Promise<Stop | undefined> {
  const { machine } = handle
  const { core } = machine
  const settled: [bigint, string][] = []
  const children = new Set<AbortController>()
  let wake = () => {}
  const waker = () => wake()
  machine.drivers.add(waker)
  options.signal?.addEventListener('abort', waker)
  try {
    while (true) {
      if (options.signal?.aborted) return undefined
      // A settle can commit, as a fetch reply finishes its receipt, so it shares the step's call.
      const replies = settled.splice(0)
      const { bytes, status } = await call(machine, () => {
        for (const [token, reply] of replies) {
          const code = core.with([reply], (text) =>
            core.exports.zembed_job_settle(job, token, text),
          )
          check(code, options.idle)
        }
        return core.buffer((out) => core.exports.zembed_job_step(job, out))
      })
      check(status, options.idle)
      const step = decode(bytes) as {
        events?: Cell.CellEvent[]
        progress?: string
        result?: Json
        state?: Json
        work?: Work[]
      }
      for (const event of step.events ?? []) options.onEvent?.(event)
      for (const item of step.work ?? []) {
        const child = new AbortController()
        children.add(child)
        const signal = AbortSignal.any([child.signal, handle.signal])
        void run(handle, item, signal, options.thrown).then((reply) => {
          // An action's signal aborts once it returns.
          child.abort()
          children.delete(child)
          settled.push([BigInt(item.token), reply])
          wake()
        })
      }
      if (step.progress === 'done') return { done: step.result ?? null }
      if (step.progress === 'idle' && step.state !== undefined) return { idle: step.state }
      if (step.progress === 'slice') {
        // Let timers and other tasks run, so a signal can stop a guest that never waits.
        await new Promise((resolve) => setTimeout(resolve))
        continue
      }
      if (!settled.length && !options.signal?.aborted)
        await new Promise<void>((resolve) => (wake = resolve))
      wake = () => {}
    }
  } finally {
    options.signal?.removeEventListener('abort', waker)
    machine.drivers.delete(waker)
    for (const child of children) child.abort(options.signal?.reason)
  }
}

type Work = {
  delayMs?: number
  id?: number
  input?: Json
  name?: string
  omitted?: boolean
  operationId?: string
  token: number
  type: 'fetch' | 'load' | 'timer' | 'tool'
  url?: string
  view?: number
}

// Each work item's reply is the JSON its token settles with.
async function run(
  handle: Handle,
  item: Work,
  signal: AbortSignal,
  thrown: ((error: unknown) => void) | undefined,
): Promise<string> {
  if (item.type === 'timer') {
    await sleep(item.delayMs ?? 0, signal)
    return '{"fired":true}'
  }
  // A load settles as a timer once every answer a backend owes has landed.
  if (item.type === 'load') {
    await handle.machine.loads.wait()
    return '{"fired":true}'
  }
  if (item.type === 'fetch') return fetchHop(handle.machine.transport, item.url ?? '', signal)
  const name = item.name ?? ''
  const dot = name.indexOf('.')
  const tool = handle.machine.tools.find((entry) => entry.name === name.slice(0, dot))
  const action = tool?.actions[name.slice(dot + 1)]
  const view = wrap(handle.machine, item.view ?? 0, signal)
  try {
    if (!action) return '{"failed":true}'
    let scoped: Invocation['sandbox'] | undefined
    const value = await action(item.input ?? null, {
      id: item.id ?? 0,
      operationId: item.operationId ?? '',
      signal,
      get sandbox() {
        return (scoped ??= invocation(view) as Invocation['sandbox'])
      },
    })
    return JSON.stringify({ value: value ?? null })
  } catch (error) {
    thrown?.(error)
    if (error instanceof Errors.ActionError) return JSON.stringify({ message: error.message })
    return '{"failed":true}'
  } finally {
    // The view expires with its action, so a retained handle refuses later calls.
    ;(view as { expired?: boolean }).expired = true
    handle.machine.core.exports.zembed_sandbox_release(view.raw)
  }
}

// Long delays wait in steps, since a web timer fires at once past 2^31 - 1 milliseconds.
async function sleep(delay: number, signal: AbortSignal) {
  let left = delay
  while (left > 0 && !signal.aborted) {
    const step = Math.min(left, 0x7fffffff)
    await new Promise<void>((resolve) => {
      const timer = setTimeout(done, step)
      signal.addEventListener('abort', done, { once: true })
      function done() {
        clearTimeout(timer)
        signal.removeEventListener('abort', done)
        resolve()
      }
    })
    left -= step
  }
}

// One checked hop. The core already checked the URL against the grant, and it refuses a body
// past its bound, so the read stops one byte after it.
async function fetchHop(
  transport: Network['transport'] | undefined,
  url: string,
  signal: AbortSignal,
): Promise<string> {
  if (!transport) return '{"unsupported":true}'
  try {
    const request = new Request(url, { credentials: 'omit', redirect: 'manual', signal })
    const response = await transport(request)
    const location = response.headers.get('location') ?? ''
    const reader = response.body?.getReader()
    const chunks: Uint8Array[] = []
    let size = 0
    while (reader && size <= Abi.bounds.maxBodyBytes) {
      const chunk = await reader.read()
      if (chunk.done) break
      size += chunk.value.length
      chunks.push(chunk.value)
    }
    if (size > Abi.bounds.maxBodyBytes) {
      await reader?.cancel()
      size = Abi.bounds.maxBodyBytes + 1
    }
    const body = new Uint8Array(size)
    for (let offset = 0, i = 0; offset < size; offset += chunks[i]!.length, i++)
      body.set(chunks[i]!.subarray(0, size - offset), offset)
    return JSON.stringify({ body: base64(body), location, status: response.status })
  } catch (error) {
    if (error instanceof Errors.ActionError)
      return JSON.stringify({ message: error.message, status: 0 })
    return '{"failed":true}'
  }
}

function wrap(machine: Machine, raw: number, parent: AbortSignal): Handle {
  const handle: Handle = {
    limits: () => capabilities(handle).limits,
    machine,
    raw,
    signal: AbortSignal.any([parent, machine.controller.signal]),
  }
  return handle
}

function live(handle: Handle) {
  if (handle.machine.core.busy()) throw cellError('busy')
  if (handle.signal.aborted || (handle as { expired?: boolean }).expired)
    throw new HostError('closed')
}

function fsCall(handle: Handle, action: string, input: Record<string, unknown>) {
  const { core } = handle.machine
  const { bytes, status } = core.with([action, JSON.stringify(input)], (name, text) =>
    core.buffer((out) => core.exports.zembed_sandbox_fs(handle.raw, name, text, out)),
  )
  check(status)
  return bytes.length ? decode(bytes) : null
}

// File bytes cross the core raw: a write's payload as its own argument, a read's reply as is.
function fsBytes(handle: Handle, action: string, input: Record<string, unknown>, data: Uint8Array) {
  const { core } = handle.machine
  const { bytes, status } = core.with([action, JSON.stringify(input), data], (name, text, raw) =>
    core.buffer((out) => core.exports.zembed_sandbox_fs_bytes(handle.raw, name, text, raw!, out)),
  )
  check(status)
  return bytes
}

const encoder = new TextEncoder()

// The %TypedArray% getters read internal slots, which no property of the array itself shadows.
const typedArray = Object.getPrototypeOf(Uint8Array.prototype) as object
const slots = Object.fromEntries(
  ['buffer', 'byteOffset', 'length'].map((name) => [
    name,
    Object.getOwnPropertyDescriptor(typedArray, name)!.get!,
  ]),
) as Record<'buffer' | 'byteOffset' | 'length', (this: Uint8Array) => never>

/** A fresh view of `value`'s bytes, or `unsupported` when `value` holds none. */
function fresh(value: Uint8Array) {
  try {
    return new Uint8Array(
      slots.buffer.call(value) as ArrayBufferLike,
      slots.byteOffset.call(value) as number,
      slots.length.call(value) as number,
    )
  } catch {
    throw new HostError('unsupported')
  }
}

function path(value: Bytes) {
  if (value instanceof Uint8Array) return new TextDecoder().decode(value)
  if (typeof value !== 'string') throw new HostError('unsupported')
  return value
}

function seconds(time: number | Date) {
  return time instanceof Date ? time.getTime() / 1000 : time
}

// A byte write returns its paths as bytes, as the volume stores them.
function bytePaths(commit: Json) {
  const value = commit as { paths?: string[] }
  if (!value || !Array.isArray(value.paths)) return commit
  return { ...value, paths: value.paths.map((item) => encoder.encode(item)) }
}

// One claim of a live mount. Each call sends its requests as JSON and their bytes in one run.
function liveSession(handle: Handle, raw: number): Live.Session {
  const { machine } = handle
  let open = true
  async function run(requests: readonly Live.Request[]) {
    if (!open) throw new HostError('closed')
    live(handle)
    if (!Array.isArray(requests) || requests.some((r) => !(r?.bytes instanceof Uint8Array)))
      throw new HostError('invalid')
    // Each request is five little-endian u32s, then its ID, path and bytes.
    const parts = requests.map(({ bytes, expectedRevision = 0, id, op, path }) => {
      const name = encoder.encode(id)
      const place = encoder.encode(path)
      const head = new Uint8Array(20)
      const words = [['read', 'append', 'replace'].indexOf(op), expectedRevision, name.length]
      ;[...words, place.length, bytes.length].forEach((word, i) =>
        new DataView(head.buffer).setUint32(i * 4, word, true),
      )
      return [head, name, place, bytes]
    })
    const data = new Uint8Array(parts.flat().reduce((size, part) => size + part.length, 0))
    parts.flat().reduce((at, part) => (data.set(part, at), at + part.length), 0)
    const reply = await pended(machine, () =>
      call(machine, () => {
        const { core } = machine
        const result = core.with([data], (bytes) =>
          core.buffer((out) => core.exports.zembed_live_execute(raw, bytes, out)),
        )
        check(result.status)
        return result.bytes
      }),
    )
    // Each reply is its revision and its length as little-endian u32s, then its bytes.
    const view = new DataView(reply.buffer, reply.byteOffset, reply.byteLength)
    const replies: Live.Reply[] = []
    for (let at = 0; at < reply.length;) {
      const revision = view.getUint32(at, true)
      const length = view.getUint32(at + 4, true)
      replies.push({ bytes: reply.slice(at + 8, at + 8 + length), revision })
      at += 8 + length
    }
    return replies
  }
  return {
    bulk: run,
    close() {
      if (!open) return
      open = false
      if (!machine.controller.signal.aborted) machine.core.exports.zembed_live_release(raw)
    },
    execute: async (request) => (await run([request]))[0]!,
  }
}

function files(handle: Handle): Files {
  const { machine } = handle
  const fs = (action: string, input: Record<string, unknown>) => {
    live(handle)
    return pended(machine, () => call(machine, () => fsCall(handle, action, input)))
  }
  // A string writes as text, and a byte array writes through the raw channel.
  const write = async (action: string, input: Record<string, unknown>, value: Bytes) => {
    if (typeof value === 'string') return bytePaths(await fs(action, { ...input, data: value }))
    if (!(value instanceof Uint8Array)) throw new HostError('unsupported')
    // Without a store the write runs before this call returns, so a fresh view of the caller's
    // bytes stands in for a copy. A store defers the write, so it takes a copy. Both read the
    // internal slots, so no getter on the caller's array runs.
    let bytes = machine.store ? new Uint8Array(value) : fresh(value)
    live(handle)
    const reply = await pended(machine, () =>
      call(machine, () => {
        try {
          return fsBytes(handle, action, input, bytes)
        } catch (error) {
          // A retry runs after the caller resumes, so it writes the bytes as they are now.
          bytes = new Uint8Array(bytes)
          throw error
        }
      }),
    )
    return bytePaths(decode(reply))
  }
  const done = async (pending: Promise<unknown>) => {
    await pending
  }
  return {
    access: (p) => done(fs('access', { path: p })),
    apply: async (mount, changes, options) => {
      keys(options, ['base'])
      const record = (input: Partial<Changes>) => ({
        deleted: input.deleted ?? [],
        directories: input.directories ?? [],
        files: Object.entries(input.files ?? {}).map(([name, data]) => ({
          data: base64(data),
          path: name,
        })),
        links: Object.entries(input.links ?? {}).map(([path, target]) => ({ path, target })),
        modes: Object.entries(input.modes ?? {}).map(([path, mode]) => ({ mode, path })),
        moved: Object.entries(input.moved ?? {}).map(([to, from]) => ({ from, to })),
        version: input.version,
      })
      const input = { base: record(options.base), changes: record(changes), path: mount }
      return (await fs('apply', input)) as Applied
    },
    claim: async (mount) => {
      live(handle)
      const raw = await pended(machine, () =>
        call(machine, () => {
          const { core } = machine
          const claimed = core.handle((out) =>
            core.with([mount], (text) => core.exports.zembed_live_claim(handle.raw, text, out)),
          )
          check(claimed.status)
          return claimed.handle
        }),
      )
      return liveSession(handle, raw)
    },
    changes: async (mount) => {
      const reply = (await fs('changes', { path: mount })) as {
        deleted: string[]
        directories: string[]
        files: { data: string; path: string }[]
        links: { path: string; target: string }[]
        modes: { mode: number; path: string }[]
        moved: { from: string; to: string }[]
        version?: string
      }
      const { links, modes, moved, version } = reply
      return {
        deleted: reply.deleted,
        directories: reply.directories,
        files: Object.fromEntries(
          reply.files.map((file) => [
            file.path,
            Uint8Array.from(atob(file.data), (c) => c.charCodeAt(0)),
          ]),
        ),
        ...(links.length && { links: Object.fromEntries(links.map((l) => [l.path, l.target])) }),
        ...(modes.length && { modes: Object.fromEntries(modes.map((m) => [m.path, m.mode])) }),
        ...(moved.length && { moved: Object.fromEntries(moved.map((m) => [m.to, m.from])) }),
        ...(version !== undefined && { version }),
      }
    },
    appendFile: async (p, d) => (await write('appendFile', { path: path(p) }, d)) as never,
    chmod: (p, mode) => done(fs('chmod', { mode, path: p })),
    chown: (p, uid, gid) => done(fs('chown', { gid, path: p, uid })),
    copyFile: (p, dest, options = {}) => done(fs('copyFile', { ...options, dest, path: p })),
    cp: (p, dest, options = {}) => done(fs('cp', { ...options, dest, path: p })),
    edit: async (file, options) => (await fs('edit', { ...options, file })) as never,
    glob: async (pattern) => (await fs('glob', { path: pattern })) as string[],
    link: (p, dest) => done(fs('link', { dest, path: p })),
    lstat: async (p) => (await fs('lstat', { path: p })) as never,
    lutimes: (p, atime, mtime) =>
      done(fs('lutimes', { atime: seconds(atime), mtime: seconds(mtime), path: p })),
    mkdir: (p, options = {}) => done(fs('mkdir', { ...options, path: p })),
    mkdtemp: async (prefix) => (await fs('mkdtemp', { path: prefix })) as string,
    readdir: async (p, options = {}) => (await fs('readdir', { ...options, path: p })) as never,
    readFile: async (p, options) => {
      if (options === 'utf8')
        return (await fs('readFile', { encoding: 'utf8', path: path(p) })) as never
      const range = (options as { range?: { length: number; offset: bigint } } | undefined)?.range
      if (
        range !== undefined &&
        (typeof range.offset !== 'bigint' ||
          range.offset < 0n ||
          !Number.isSafeInteger(range.length) ||
          range.length < 0)
      )
        throw new HostError('invalid-range')
      // The core reads a 64-bit offset. Past 2^53 no file reaches, so the read is empty.
      const offset = range && (range.offset > 2n ** 53n ? 2 ** 53 : Number(range.offset))
      const input = range && { length: range.length, offset }
      const read = { encoding: 'buffer', path: path(p), range: input }
      live(handle)
      return (await pended(machine, () =>
        call(machine, () => fsBytes(handle, 'readFile', read, new Uint8Array())),
      )) as never
    },
    readlink: async (p) => (await fs('readlink', { path: p })) as string,
    readText: async (p, options = {}) => (await fs('readText', { ...options, path: p })) as never,
    realpath: async (p) => (await fs('realpath', { path: p })) as string,
    rename: (p, dest) => done(fs('rename', { dest, path: p })),
    rm: (p, options = {}) => done(fs('rm', { ...options, path: p })),
    rmdir: (p, options = {}) => done(fs('rmdir', { ...options, path: p })),
    stat: async (p) => (await fs('stat', { path: p })) as never,
    symlink: (target, p) => done(fs('symlink', { path: p, target })),
    truncate: async (p, length = 0) => {
      if (!Number.isSafeInteger(length) || length < 0) throw new HostError('invalid-range')
      await fs('truncate', { length, path: p })
    },
    unlink: (p) => done(fs('unlink', { path: p })),
    utimes: (p, atime, mtime) =>
      done(fs('utimes', { atime: seconds(atime), mtime: seconds(mtime), path: p })),
    writeFile: async (p, d, options) =>
      (await write('writeFile', { mode: options?.mode ?? 'upsert', path: path(p) }, d)) as never,
    writeText: async (target, text) => {
      if (typeof text !== 'string' || !text.isWellFormed()) throw new HostError('invalid-text')
      return (await fs(
        'writeText',
        typeof target === 'string' ? { path: target, text } : { file: target as WholeFile, text },
      )) as never
    },
  }
}

// Result JSON already has the shape of `Result`. A stop without one reads as cancelled.
function result(stop: Stop | undefined): Result {
  if (!stop || !('done' in stop)) return cancelled
  const value = stop.done as Result
  if (value?.status === 'cancelled') return cancelled
  return value
}

function javascript(handle: Handle): Namespaces['js'] {
  const { machine } = handle
  return {
    async exec(source, options = {}) {
      live(handle)
      keys(options, ['bytes', 'context', 'id', 'limits', 'onEvent', 'tools', 'signal'])
      if (
        typeof source !== 'string' ||
        (options.signal !== undefined && !(options.signal instanceof AbortSignal)) ||
        (options.onEvent !== undefined && typeof options.onEvent !== 'function')
      )
        throw new HostError('unsupported')
      ceiling(options.limits, handle.limits())
      names(options.tools)
      // A run takes a cell's inputs, under the same bounds.
      const text = JSON.stringify(options.context)
      if (text !== undefined && encoder.encode(text).length > Abi.bounds.maxContextBytes)
        throw cellError('invalid-limit')
      const { core } = machine
      const json = JSON.stringify({
        bytes: handles(options.bytes),
        context: options.context,
        id: options.id,
        limits: options.limits ?? {},
        tools: options.tools,
      })
      if (options.signal?.aborted) return cancelled
      if (options.id !== undefined && machine.store) await journal(machine)
      const job = await call(machine, () =>
        jobOf(handle, (out) =>
          core.with([source, json], (s, o) =>
            core.exports.zembed_sandbox_exec(handle.raw, s, o, out),
          ),
        ),
      )
      try {
        const signal = AbortSignal.any([handle.signal, ...(options.signal ? [options.signal] : [])])
        return result(await drive(handle, job, { onEvent: options.onEvent, signal }))
      } finally {
        core.exports.zembed_job_release(job)
      }
    },
  }
}

// A named run reads its journal during steps, so every block of the journal enters the cache.
// The head holds the journal's roots after its fixed fields (`seal` in src/files/storage.zig):
// the claim count, a bit per chain with a root, a bit per legacy root, then each root.
async function journal(machine: Machine) {
  const { store } = machine
  const id = machine.heads[0]
  if (!store || !id) throw new HostError('unsupported')
  const legacy = `\0net:${await hex(id)}`
  await store.serial(async () => {
    await store.refresh(id)
    const head = store.head(id)
    if (!head || new TextDecoder().decode(head.subarray(0, 4)) !== 'ZFS2') return
    const view = new DataView(head.buffer, head.byteOffset, head.byteLength)
    const hops = view.getUint32(96, true)
    const present = view.getUint32(100, true)
    const old = view.getUint32(104, true)
    let at = 108
    for (let chain = 0; chain < 32; chain++) {
      if (!((present >>> chain) & 1)) continue
      let where = (old >>> chain) & 1 ? legacy : id
      let cursor: string | undefined = hexOf(head.subarray(at, (at += 32)))
      for (let left = 3 * hops + 1; cursor && left > 0; left--) {
        const row = JSON.parse(new TextDecoder().decode(await block(store, where, cursor))) as {
          legacy?: boolean
          outcome?: string | null
          previous?: string | null
        }
        if (row.outcome) await block(store, where, row.outcome)
        if (row.legacy) where = legacy
        cursor = row.previous ?? undefined
      }
    }
  })
}

function hexOf(bytes: Uint8Array) {
  return [...bytes].map((byte) => byte.toString(16).padStart(2, '0')).join('')
}

function receipts(machine: Machine, handle: Handle): Net {
  async function run(action: string, input: Json) {
    live(handle)
    await journal(machine)
    const { core } = machine
    const { bytes, status } = await call(machine, () =>
      core.with([action, JSON.stringify(input)], (name, text) =>
        core.buffer((out) => core.exports.zembed_sandbox_net(handle.raw, name, text, out)),
      ),
    )
    check(status)
    return bytes
  }
  return {
    async reconcile(id, reply) {
      if (typeof id !== 'string') throw new HostError('unsupported')
      if (reply !== null && (!reply || typeof reply.status !== 'number'))
        throw new HostError('unsupported')
      const body = typeof reply?.body === 'string' ? encoder.encode(reply.body) : reply?.body
      if (body !== undefined && !(body instanceof Uint8Array)) throw new HostError('unsupported')
      await run('reconcile', {
        id,
        reply: reply && {
          body: base64(body ?? new Uint8Array()),
          ...(reply.location === undefined ? {} : { location: reply.location }),
          status: reply.status,
        },
      })
    },
    async uncertain() {
      return Object.freeze(decode(await run('uncertain', null)) as Net.Uncertain[])
    },
  }
}

async function block(store: External.Driver, id: string, name: string) {
  const digest = Uint8Array.from(name.match(/../g) ?? [], (pair) => parseInt(pair, 16))
  const bytes = await store.read(id, digest)
  store.feed(bytes)
  return bytes
}

function restoreCheckpoint(handle: Handle, options: Cell.Recovery & { language: Name }) {
  live(handle)
  const { core, store } = handle.machine
  store?.ready()
  if (!(options.checkpoint instanceof Uint8Array)) throw cellError('invalid-snapshot')
  const job = jobOf(
    handle,
    (out) =>
      core.with(
        [options.language, options.checkpoint, JSON.stringify(options.replies ?? [])],
        (language, bytes, replies) =>
          core.exports.zembed_sandbox_restore_checkpoint(handle.raw, language, bytes, replies, out),
      ),
    true,
  )
  return cell(handle, job)
}

function scripts(handle: Handle, language: 'sh' | 'py'): Cell.Scripts<ShellTypes.Result> {
  return {
    restore(input) {
      policy(input, ['checkpoint', 'replies'])
      return restoreCheckpoint(handle, { ...input, language }) as Cell.Script<ShellTypes.Result>
    },
    spawn(source, options = {}) {
      live(handle)
      if (typeof source !== 'string') throw new HostError('invalid-text')
      policy(options, ['answers', 'argv', 'deterministic', 'id', 'stdin'])
      const { deterministic } = options
      const json = JSON.stringify({
        ...options,
        // The core reads a seed's decimal text, so a bigint above 2^53 keeps every bit.
        deterministic: deterministic && { ...deterministic, seed: String(deterministic.seed) },
        language,
      })
      const { core } = handle.machine
      const job = jobOf(
        handle,
        (out) =>
          core.with([source, json], (s, o) =>
            core.exports.zembed_sandbox_spawn(handle.raw, s, o, out),
          ),
        true,
      )
      return cell(handle, job) as Cell.Script<ShellTypes.Result>
    },
  }
}

function shell(handle: Handle): Namespaces['sh'] {
  return {
    async exec(source) {
      live(handle)
      if (typeof source !== 'string') throw new HostError('invalid-text')
      const { core } = handle.machine
      return script<ShellTypes.Result>(handle, (out) =>
        core.with([source], (text) => core.exports.zembed_sandbox_sh(handle.raw, text, out)),
      )
    },
    async inspect(source, options = {}) {
      live(handle)
      if (typeof source !== 'string') throw new HostError('invalid-text')
      keys(options, ['exec'])
      const exec = options.exec === true ? 1 : 0
      const { core } = handle.machine
      const { bytes, status } = await call(handle.machine, () =>
        core.with([source], (text) =>
          core.buffer((out) => core.exports.zembed_sandbox_sh_inspect(handle.raw, text, exec, out)),
        ),
      )
      check(status)
      return decode(bytes) as ShellTypes.Inspection
    },
  }
}

function python(handle: Handle): Namespaces['py'] {
  return {
    async exec(source, options = {}) {
      live(handle)
      if (typeof source !== 'string') throw new HostError('invalid-text')
      keys(options, ['argv', 'stdin'])
      const { core } = handle.machine
      const json = JSON.stringify({ argv: options.argv, stdin: options.stdin })
      return script<PythonTypes.Result>(handle, (out) =>
        core.with([source, json], (text, input) =>
          core.exports.zembed_sandbox_py(handle.raw, text, input, out),
        ),
      )
    },
  }
}

// A shell or Python job reports a load while a lazy file's answers are still owed.
async function script<result>(handle: Handle, start: (out: number) => number) {
  const { machine } = handle
  const job = await call(machine, () => jobOf(handle, start))
  try {
    const stop = await drive(handle, job, { signal: handle.signal })
    if (!stop || !('done' in stop)) throw new HostError('closed')
    return stop.done as result
  } finally {
    machine.core.exports.zembed_job_release(job)
  }
}

async function invoke(handle: Handle, name: string, input: Json | undefined) {
  live(handle)
  const { core } = handle.machine
  const text = input === undefined ? '' : JSON.stringify(input)
  const job = await call(handle.machine, () =>
    jobOf(handle, (out) =>
      core.with([name, text], (n, i) => core.exports.zembed_sandbox_invoke(handle.raw, n, i, out)),
    ),
  )
  let thrown: { error: unknown } | undefined
  try {
    const stop = await drive(handle, job, {
      signal: handle.signal,
      thrown: (error) => (thrown = { error }),
    })
    if (!stop || !('done' in stop)) throw new HostError('closed')
    const answer = stop.done as { message?: string; value?: Json }
    if (answer.message === undefined) return answer.value ?? null
    if (thrown) throw thrown.error
    throw new Errors.ActionError(answer.message)
  } finally {
    core.exports.zembed_job_release(job)
  }
}

type Methods = Record<string, Record<string, (input?: Json) => Promise<Json>>>

function actions(handle: Handle) {
  const result: Methods = {}
  for (const { name, actions: handlers } of handle.machine.tools) {
    const methods: Methods[string] = {}
    for (const key of Object.keys(handlers))
      methods[key] = (input) => invoke(handle, `${name}.${key}`, input)
    result[name] = methods
  }
  return result
}

// An action's view: the caller's grants, which expire when the action returns.
function invocation(handle: Handle) {
  return { ...actions(handle), fs: files(handle), js: javascript(handle) }
}

function capabilities(handle: Handle): Capabilities {
  const { core } = handle.machine
  const { bytes, status } = core.buffer((out) =>
    core.exports.zembed_sandbox_capabilities(handle.raw, out),
  )
  check(status)
  const json = decode(bytes) as Capabilities & { cwd: string | null; permissions: object | null }
  const { cwd, permissions, ...rest } = json
  return Object.freeze({
    ...rest,
    env: Object.freeze(rest.env),
    languages: Object.freeze(rest.languages),
    limits: Object.freeze(rest.limits),
    net: Object.freeze(rest.net),
    tools: Object.freeze(rest.tools),
    ...(cwd !== null && { cwd }),
    ...(permissions !== null && { permissions: Object.freeze(permissions) }),
  }) as Capabilities
}

function view(handle: Handle): Installed {
  const caps = capabilities(handle)
  const { machine } = handle
  return {
    ...actions(handle),
    capabilities: caps,
    async declarations() {
      live(handle)
      const { core } = machine
      const { bytes, status } = core.buffer((out) =>
        core.exports.zembed_sandbox_declarations(handle.raw, out),
      )
      check(status)
      return new TextDecoder().decode(bytes)
    },
    ...(machine.files && { fs: files(handle) }),
    ...(machine.js && { js: javascript(handle) }),
    ...(machine.python && { py: python(handle) }),
    ...(machine.shell && { sh: shell(handle) }),
    scope(options) {
      live(handle)
      keys(options, ['cwd', 'limits', 'permissions', 'tools'])
      ceiling(options.limits, caps.limits)
      names(options.tools)
      if (options.permissions !== undefined) {
        keys(options.permissions, ['env', 'net', 'read', 'write'])
        for (const list of Object.values(options.permissions)) names(list)
      }
      // The returned view's closures must not capture the instance, which a close releases.
      const scoped = scopeHandle(handle, options)
      check(scoped.status)
      const controller = new AbortController()
      const child = wrap(
        machine,
        scoped.handle,
        AbortSignal.any([handle.signal, controller.signal]),
      )
      return {
        ...view(child),
        revoke() {
          controller.abort()
          machine.core.exports.zembed_sandbox_revoke(child.raw)
          for (const wake of machine.drivers) wake()
        },
      }
    },
  }
}

function scopeHandle(handle: Handle, options: Scope) {
  const { core } = handle.machine
  const { raw } = handle
  const json = JSON.stringify({ ...options, limits: options.limits ?? {} })
  return core.handle((out) =>
    core.with([json], (text) => core.exports.zembed_sandbox_scope(raw, text, out)),
  )
}

type Installed = Partial<Namespaces> & {
  capabilities: Capabilities
  declarations(): Promise<string>
  scope(options: Scope): Installed & { revoke(): void }
}

function spawnJson(options: Cell.spawn.Options) {
  policy(options, [
    'allTools',
    'answers',
    'bytes',
    'context',
    'deterministic',
    'id',
    'limits',
    'storageBytes',
    'stored',
    'timers',
    'typescript',
  ])
  const { deterministic } = options
  return JSON.stringify({
    ...options,
    bytes: handles(options.bytes, () => cellError('invalid-policy')),
    context: context(options.context),
    // The core reads a seed's decimal text, so a bigint above 2^53 keeps every bit.
    deterministic: deterministic && {
      seed: String(deterministic.seed),
      startedAt: deterministic.startedAt,
    },
    limits: cellLimits(options.limits),
  })
}

// Cell options refuse an unknown key as a policy the cell cannot apply.
function policy(input: object, allowed: readonly string[]) {
  try {
    keys(input, allowed)
  } catch {
    throw cellError('invalid-policy')
  }
}

function restoreJson(options: { limits?: Cell.Limits }) {
  return JSON.stringify({ limits: cellLimits(options.limits) })
}

function snapshotOf(input: { snapshot: Uint8Array }) {
  if (!input || typeof input !== 'object' || !(input.snapshot instanceof Uint8Array))
    throw new Errors.HostError('invalid-snapshot', 'invalid-snapshot')
  return input.snapshot
}

// A retained report must still list its own calls after later steps or close. The core
// renumbers slots on a full report, so each generation owns a separate array.
function pendingViews() {
  type Slot = { call: Cell.Call; until: number }
  let slots: Slot[] = []
  let version = 0
  return (delta: Cell.State & { removed?: readonly number[] }, published?: () => void) => {
    const { pending, removed, ...report } = delta
    if (!removed) slots = []
    const current = slots
    const stop = ++version
    for (const slot of removed ?? []) current[slot]!.until = stop
    for (const call of pending) current.push({ call, until: Infinity })
    const end = current.length
    let calls: readonly Cell.Call[] | undefined

    // Even a report read after close must cross its own publication barrier.
    if (published) {
      for (const [key, value] of Object.entries(report))
        Object.defineProperty(report, key, {
          get() {
            published()
            return value
          },
        })
    }
    return Object.defineProperty(report, 'pending', {
      enumerable: true,
      get() {
        published?.()
        // A caller can mutate a tool input. Keep the next report independent of that copy.
        return (calls ??= structuredClone(
          current
            .slice(0, end)
            .filter((slot) => stop < slot.until)
            .map((slot) => slot.call),
        ))
      },
    }) as Cell.State
  }
}

// A manual cell over one job. Every method checks the cell and its sandbox first.
function cell(handle: Handle, job: number, release?: (state: Cell.State) => void): Cell.Cell {
  const { machine } = handle
  const view = pendingViews()
  // A released job has no state, so a closed cell keeps the one it read last.
  let closed: Cell.State | undefined
  // The core may finish before the asynchronous store rejects its final write. Only the
  // step returned by the driver has crossed the publication boundary.
  let outcome: Result | undefined
  let running = false
  function read(published?: () => void): Cell.State {
    if (closed) return closed
    const { bytes, status } = machine.core.buffer((out) =>
      machine.core.exports.zembed_job_delta(job, out),
    )
    check(status, true)
    return view(decode(bytes) as unknown as Cell.State, published)
  }
  function active() {
    if (running || machine.core.busy()) throw cellError('busy')
    if (closed || machine.controller.signal.aborted) throw cellError('closed')
  }
  function step(run: () => number) {
    active()
    machine.store?.ready()
    const status = run()
    const published = machine.store?.defer()
    check(status, true)
    return read(published)
  }
  function close() {
    if (closed) return
    if (running) throw cellError('busy')
    closed = read()
    machine.core.exports.zembed_job_release(job)
    release?.(closed)
  }
  async function next() {
    if (outcome !== undefined) return undefined
    active()
    running = true
    try {
      const stop = await drive(handle, job, { idle: true, signal: handle.signal })
      if (stop && 'idle' in stop) return stop.idle as unknown as Cell.State
      outcome = result(stop)
      return undefined
    } finally {
      running = false
    }
  }
  return {
    [Symbol.dispose]: close,
    async checkpoint() {
      active()
      return call(machine, () => {
        active()
        const { bytes, status } = machine.core.buffer((out) =>
          machine.core.exports.zembed_job_checkpoint(job, out),
        )
        check(status, true)
        return bytes
      })
    },
    close,
    next,
    proceed: () => step(() => machine.core.exports.zembed_job_proceed(job)),
    reject: ({ id, message, now }) =>
      step(() =>
        machine.core.with([message], (text) =>
          machine.core.exports.zembed_job_reject(job, id, text, now ?? Number.NaN),
        ),
      ),
    resolve: ({ id, value, now }) =>
      step(() =>
        machine.core.with([JSON.stringify(value ?? null)], (text) =>
          machine.core.exports.zembed_job_resolve(job, id, text, now ?? Number.NaN),
        ),
      ),
    get result() {
      return outcome
    },
    snapshot() {
      active()
      machine.store?.ready()
      const { bytes, status } = machine.core.buffer((out) =>
        machine.core.exports.zembed_job_snapshot(job, out),
      )
      check(status, true)
      return bytes
    },
    get state() {
      if (machine.controller.signal.aborted) throw cellError('closed')
      machine.store?.ready()
      return read()
    },
    takeAnswers() {
      active()
      machine.store?.ready()
      const { bytes, status } = machine.core.buffer((out) =>
        machine.core.exports.zembed_job_answers(job, out),
      )
      check(status, true)
      return decode(bytes) as unknown as Cell.Answer[]
    },
    async *[Symbol.asyncIterator]() {
      try {
        while (true) {
          const state = await next()
          if (!state) return outcome!
          yield state
        }
      } finally {
        if (outcome === undefined) close()
      }
    },
  }
}

type Listener = { name: string; listener: (event: Cell.CellEvent) => void }

function session(handle: Handle, raw: number): Cell.Session {
  const { machine } = handle
  const listeners: Listener[] = []
  let closed = false
  let current: { job: number; cell: Cell.Cell } | undefined
  // A turn borrows the session until it ends, so another turn or a close waits.
  let running = false
  let discarded = false
  function active() {
    if (machine.core.busy()) throw cellError('busy')
    if (closed || discarded || machine.controller.signal.aborted) throw cellError('closed')
  }
  function idle() {
    active()
    if (running || pending()) throw cellError('busy')
  }
  function pending() {
    if (!current) return false
    const { status } = current.cell.state
    // A finished turn returns the session, and its cell refuses later calls.
    if (status === 'ok' || status === 'failed' || status === 'limited') {
      const done = current
      current = undefined
      done.cell.close()
      return false
    }
    return true
  }
  // A name and function pair registers once. Each registration removes only itself.
  function on(name: string, listener: (event: never) => void) {
    active()
    if (listeners.some((entry) => entry.name === name && entry.listener === listener))
      return () => {}
    const entry = { listener, name } as Listener
    listeners.push(entry)
    return () => {
      const index = listeners.indexOf(entry)
      if (index >= 0) listeners.splice(index, 1)
    }
  }
  function off(name: string, listener: (event: never) => void) {
    const index = listeners.findIndex((entry) => entry.name === name && entry.listener === listener)
    if (index >= 0) listeners.splice(index, 1)
  }
  function turn(options: { limits?: object; tools?: readonly string[]; typescript?: boolean }) {
    policy(options, ['limits', 'onEvent', 'signal', 'tools', 'typescript'])
    try {
      names(options.tools)
    } catch {
      throw cellError('invalid-policy')
    }
    // A turn keeps the session's heap.
    if (options.limits !== undefined) policy(options.limits, ['maxChecks', 'slice'])
    return JSON.stringify({
      limits: cellLimits(options.limits),
      tools: options.tools,
      typescript: options.typescript,
    })
  }
  function claim(job: number) {
    // Closing an unfinished turn discards the session, as its realm stopped mid-turn.
    const entry = {
      cell: cell(handle, job, (state) => {
        if (state.status === 'waiting' || state.status === 'paused') discarded = true
        current = undefined
      }),
      job,
    }
    current = entry
    return entry.cell
  }
  return {
    addEventListener: on as never,
    close() {
      if (closed) return
      if (running || machine.core.busy()) throw cellError('busy')
      closed = true
      current?.cell.close()
      listeners.length = 0
      machine.core.exports.zembed_session_release(raw)
    },
    get current() {
      if (pending()) return current!.cell
      if (closed) return undefined
      const found = machine.core.handle((out) =>
        machine.core.exports.zembed_session_current(raw, out),
      )
      if (found.status) return undefined
      return claim(found.handle)
    },
    async exec(source, options = {}) {
      if (typeof source !== 'string') throw new HostError('unsupported')
      const json = turn(options)
      idle()
      if (options.signal?.aborted) return cancelled
      running = true
      const job = await call(machine, () =>
        jobOf(
          handle,
          (out) =>
            machine.core.with([source, json], (s, o) =>
              machine.core.exports.zembed_session_exec(raw, s, o, out),
            ),
          true,
        ),
      ).catch((error: unknown) => {
        running = false
        throw error
      })
      const onEvent = (event: Cell.CellEvent) => {
        // Listeners added during an event start with the next one.
        for (const { listener, name } of listeners.slice())
          if (name === 'event' || name === event.type) listener(event)
        options.onEvent?.(event)
      }
      try {
        const signal = AbortSignal.any([handle.signal, ...(options.signal ? [options.signal] : [])])
        return result(await drive(handle, job, { onEvent, signal }))
      } finally {
        running = false
        machine.core.exports.zembed_job_release(job)
      }
    },
    off: off as never,
    on: on as never,
    removeEventListener: off as never,
    snapshot() {
      active()
      machine.store?.ready()
      const { bytes, status } = machine.core.buffer((out) =>
        machine.core.exports.zembed_session_snapshot(raw, out),
      )
      check(status, true)
      return bytes
    },
    spawn(source, options = {}) {
      if (typeof source !== 'string') throw new HostError('unsupported')
      const json = turn(options)
      idle()
      machine.store?.ready()
      const job = jobOf(
        handle,
        (out) =>
          machine.core.with([source, json], (s, o) =>
            machine.core.exports.zembed_session_spawn(raw, s, o, out),
          ),
        true,
      )
      return claim(job)
    },
  }
}

function cells(handle: Handle): Cells {
  return {
    restore(input) {
      live(handle)
      if (input && typeof input === 'object' && 'checkpoint' in input) {
        policy(input, ['checkpoint', 'replies'])
        return restoreCheckpoint(handle, { ...input, language: 'js' })
      }
      const job = jobOf(
        handle,
        (out) =>
          handle.machine.core.with([snapshotOf(input), restoreJson(input)], (s, o) =>
            handle.machine.core.exports.zembed_sandbox_restore(handle.raw, s, o, out),
          ),
        true,
      )
      return cell(handle, job)
    },
    session: {
      create(options = {}) {
        live(handle)
        policy(options, [
          'allTools',
          'bytes',
          'context',
          'limits',
          'storageBytes',
          'stored',
          'timers',
        ])
        const json = JSON.stringify({
          ...options,
          bytes: handles(options.bytes, () => cellError('invalid-policy')),
          context: context(options.context),
          limits: cellLimits(options.limits),
        })
        const raw = jobOf(
          handle,
          (out) =>
            handle.machine.core.with([json], (o) =>
              handle.machine.core.exports.zembed_session_create(handle.raw, o, out),
            ),
          true,
        )
        return session(handle, raw)
      },
      restore(input) {
        live(handle)
        const raw = jobOf(
          handle,
          (out) =>
            handle.machine.core.with([snapshotOf(input), restoreJson(input)], (s, o) =>
              handle.machine.core.exports.zembed_session_restore(handle.raw, s, o, out),
            ),
          true,
        )
        return session(handle, raw)
      },
    },
    spawn(source, options = {}) {
      live(handle)
      if (typeof source !== 'string') throw new HostError('unsupported')
      handle.machine.store?.ready()
      const job = jobOf(
        handle,
        (out) =>
          handle.machine.core.with([source, spawnJson(options)], (s, o) =>
            handle.machine.core.exports.zembed_sandbox_spawn(handle.raw, s, o, out),
          ),
        true,
      )
      return cell(handle, job)
    },
  }
}

// Validate sources before creation, so a bad callback never reaches a guest.
function sources(options: Sources): Sources {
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

/** The module a sandbox's tools select: its library, Intl and interpreters. */
function select(tools: Tools): Core.Selection {
  const js = tools.find((item): item is JavaScript => item?.name === 'js')
  const shell = tools.some((item) => item?.name === 'sh')
  const python = tools.some((item) => item?.name === 'py')
  let lib = 0
  let intl = false
  for (const name of js?.cells.lib ?? []) {
    // Intl and Temporal share one image, in the tsconfig names of their declarations.
    if (name === 'esnext.intl' || name === 'esnext.temporal') intl = true
    else {
      const index = ['esnext', 'web', 'node'].indexOf(name)
      if (index < 0) throw new TypeError('Unknown library.')
      lib = Math.max(index, lib)
    }
  }
  const image = js?.cells.image
  if (image) {
    const recorded = Core.stamp(image)
    if (!recorded) throw new Errors.HostError('invalid-image', 'Invalid image.')
    if (js.cells.lib && (lib !== recorded.lib || (intl && !recorded.intl)))
      throw new TypeError('Library mismatch.')
    return { intl: recorded.intl, lib: recorded.lib, python, shell }
  }
  return { intl, lib, python, shell }
}

/**
 * Fetch and compile the module that `create` with the same tools loads, ahead of the first
 * sandbox. Each module compiles once per process, and every sandbox that selects it reuses it.
 * @example
 * ```ts
 * import { Sandbox } from 'zembed'
 * import { javascript } from 'zembed/tools'
 *
 * await Sandbox.prefetch({ tools: [javascript({ lib: ['web'] })] })
 * await using sandbox = await Sandbox.create({ tools: [javascript({ lib: ['web'] })] })
 * ```
 */
export async function prefetch(options: prefetch.Options = {}): Promise<void> {
  const { tools = [] } = options
  if (!Array.isArray(tools)) throw new HostError('unsupported')
  await Core.compile(select(tools))
}

/** Prefetch options. */
export declare namespace prefetch {
  /** The tools of the sandboxes that will use the module. */
  type Options = { tools?: Tools }
}

function toolJson(item: Tools[number], custom: readonly Captured[]): Json {
  if (item.name === 'js') {
    const { cells } = item as JavaScript
    return {
      lib: cells.lib ?? [],
      type: 'javascript',
      typescript: cells.typescript ?? true,
      ...(cells.image && { image: base64(cells.image) }),
      ...(cells.limits && { limits: cells.limits as Json }),
      ...(cells.locales && {
        locales: Object.entries(cells.locales).map(([tag, data]) => ({ data: base64(data), tag })),
      }),
    }
  }
  if (item.name === 'fs') {
    const fs = item as Filesystem
    const backends = fs.backend ? [fs.backend] : Object.values(fs.mounts ?? {})
    return {
      backend: !!fs.backend,
      // The core serves each repository itself, and the host only fetches for it.
      github: backends.flatMap(({ repository }, place) => {
        if (!repository) return []
        const { owner, preload = [], ref, repo, token } = repository
        return [{ owner, place, preload, ref: ref ?? 'HEAD', repo, ...(token && { token }) }]
      }),
      // A live mount's worker answers only the claim's calls. Each takes four binding parts.
      live: backends.flatMap(({ live }, place) => (live ? [place] : [])),
      liveBindings: backends.flatMap(({ live }) => {
        if (!live) return []
        // Four empty parts name a mount without a binding.
        if (!live.binding) return ['', '', '', '']
        const { incarnation, provider, tenant, workspace } = live.binding
        return [tenant, provider, workspace, incarnation]
      }),
      liveBytes: backends.flatMap(({ live }) => (live ? [live.maxBytes] : [])),
      mounts: Object.keys(fs.mounts ?? {}),
      // A backend without `write` is read-only, and the sandbox keeps its edits.
      readOnly: backends
        .map((backend, place) => (backend.write || backend.live ? -1 : place))
        .filter((place) => place >= 0),
      root: fs.root ?? '/work',
      type: 'fs',
    }
  }
  if (item.name === 'sh') return { type: 'sh' }
  if (item.name === 'py') return { type: 'py' }
  if (item.name === 'net') return { type: 'network' }
  const tool = custom.find((entry) => entry.name === item.name)!
  return {
    actions: Object.entries(tool.actions).map(([name, { description, input }]) => {
      const schema =
        input && (input['~standard'].jsonSchema?.input({ target: 'draft-2020-12' }) ?? {})
      return {
        name,
        ...(description !== undefined && { description }),
        ...(schema && { schema: JSON.stringify(schema) }),
        ...(tool.sync && { sync: true }),
      }
    }),
    name: tool.name,
    type: 'tool',
  }
}

// Statuses and kinds match `backend` in src/abi/contract.zon.
const failures: Readonly<Record<string, number>> = {
  EACCES: Abi.backendReplies.denied,
  EBUSY: Abi.backendReplies.busy,
  EEXIST: Abi.backendReplies.exists,
  EINVAL: Abi.backendReplies.invalidPath,
  EISDIR: Abi.backendReplies.isDirectory,
  ENOENT: Abi.backendReplies.notFound,
  ENOTDIR: Abi.backendReplies.notDirectory,
  ENOTEMPTY: Abi.backendReplies.notEmpty,
  EXDEV: Abi.backendReplies.crossDevice,
  // A live mount's worker throws its refusal by name.
  conflict: Abi.backendReplies.conflict,
  denied: Abi.backendReplies.denied,
  fenced: Abi.backendReplies.fenced,
  invalid: Abi.backendReplies.invalid,
  limit: Abi.backendReplies.limit,
  'not-found': Abi.backendReplies.notFound,
  uncertain: Abi.backendReplies.uncertain,
  unsupported: Abi.backendReplies.unsupported,
}

/** The answers fs backends still owe. The core keeps each one once it lands. */
type Loads = {
  /** Passes a late answer to the core, once the sandbox exists. */
  answer?: (op: number, name: string, arg: Uint8Array, reply: Core.Backend) => void
  /** Waits until every answer a backend owes has landed. */
  wait(): Promise<void>
  waiting: Set<Promise<void>>
}

function loads(): Loads {
  const state: Loads = {
    async wait() {
      while (state.waiting.size) await Promise.all(state.waiting)
    },
    waiting: new Set(),
  }
  return state
}

// Retries a file call the core refused with `pending` once the answers it waits on land.
async function pended<T>(machine: Machine, run: () => Promise<T>): Promise<T> {
  for (let tries = 0; ; tries++) {
    try {
      return await run()
    } catch (error) {
      if (!(error instanceof HostError) || error.code !== 'pending') throw error
      if (tries === Abi.bounds.maxBackendRetries) throw error
      await machine.loads.wait()
    }
  }
}

// A backend that returns a promise answers `pending`, and its answer goes to the core when it
// lands. The core serves the retry from its table, so each backend call runs once.
function serve(backend: Backend, state: Loads, tagged: number, name: string, arg: Uint8Array) {
  const op = tagged & 0xff
  let value: unknown
  try {
    value = dispatch(backend, op, name, arg)
  } catch (error) {
    return refusal(error, op)
  }
  if (!(value instanceof Promise)) return reply(op, value)
  const copy = arg.slice()
  const settled: Promise<void> = value.then(
    (result) => land(reply(op, result)),
    (error) => land(refusal(error, op)),
  )
  function land(answer: Core.Backend) {
    state.waiting.delete(settled)
    state.answer?.(tagged, name, copy, answer)
  }
  state.waiting.add(settled)
  return { code: Abi.backendReplies.pending }
}

// The core sends a change call only to a backend with `write`, which an overlay never is.
function dispatch(backend: Backend, op: number, name: string, arg: Uint8Array): unknown {
  const { live, mkdir, remove, rename, repository, write } = backend
  if (op === Abi.backendOps.fetch && repository) return fetched(repository, name, arg)
  if (op >= Abi.backendOps.binding && live) return work(live.worker, op, name, arg)
  if (op === Abi.backendOps.read) return backend.read(name)
  if (op === Abi.backendOps.list) return backend.list(name)
  if (op === Abi.backendOps.stat) return backend.stat(name)
  if (op === Abi.backendOps.version) return backend.version
  // A change's path ends with a zero byte and the change's operation ID.
  const zero = name.indexOf('\0')
  const path = zero < 0 ? name : name.slice(0, zero)
  const change = { operationId: zero < 0 ? '' : name.slice(zero + 1) }
  if (op === Abi.backendOps.write && write) return write.call(backend, path, arg, change)
  if (op === Abi.backendOps.mkdir && mkdir) return mkdir.call(backend, path, change)
  if (op === Abi.backendOps.remove && remove) return remove.call(backend, path, change)
  if (op === Abi.backendOps.rename && rename)
    return rename.call(backend, path, new TextDecoder().decode(arg), change)
  throw new TypeError('operation')
}

// Runs one worker call the core asks for: the binding, a claim or one effect. A binding crosses
// as its four parts, each ending in a zero byte, and numbers as little-endian u32s.
function work(worker: Live.Worker, op: number, name: string, arg: Uint8Array) {
  const view = new DataView(arg.buffer, arg.byteOffset, arg.byteLength)
  // A worker without `binding` or `claim` answers `unsupported`, and the core supplies both.
  const absent = () => {
    throw Object.assign(new Error('unsupported'), { code: 'unsupported' })
  }
  if (op === Abi.backendOps.binding) return worker.binding ? worker.binding() : absent()
  if (op === Abi.backendOps.claim) {
    if (!worker.claim) return absent()
    const [tenant, provider, workspace, incarnation] = new TextDecoder()
      .decode(arg.subarray(6))
      .split('\0') as [string, string, string, string]
    const grants = { maxBytes: view.getUint32(2, true), read: !!arg[0], write: !!arg[1] }
    // A claim without binding parts belongs to a mount without a binding.
    const expected = arg.length > 6 ? { incarnation, provider, tenant, workspace } : undefined
    return worker.claim(expected, grants)
  }
  const [epoch, code, revision, size] = [0, 4, 8, 12].map((at) => view.getUint32(at, true))
  const request = {
    bytes: arg.slice(16 + size!),
    id: new TextDecoder().decode(arg.subarray(16, 16 + size!)),
    op: (['read', 'append', 'replace'] as const)[code!],
    path: name,
    ...(revision && { expectedRevision: revision }),
  }
  return worker.execute(epoch!, request as Live.Request)
}

// Sends one GET the core asks for. The argument holds one `Name: value` header per line.
async function fetched(repository: Repository, url: string, arg: Uint8Array) {
  const headers = new TextDecoder()
    .decode(arg)
    .split('\n')
    .filter(Boolean)
    .map((line) => {
      const colon = line.indexOf(':')
      return [line.slice(0, colon), line.slice(colon + 1).trim()] as [string, string]
    })
  const response = await (repository.fetch ?? globalThis.fetch)(url, { headers })
  return { body: new Uint8Array(await response.arrayBuffer()), status: response.status }
}

// Encodes a method's result as its call's reply bytes.
function reply(op: number, value: unknown): Core.Backend {
  const kind = (type: unknown) => {
    const code = ['file', 'directory', 'symlink'].indexOf(type as string)
    if (code < 0) throw new TypeError('kind')
    return code
  }
  try {
    // A response is its status, two bytes little-endian, then its body.
    if (op === Abi.backendOps.fetch) {
      const { body, status } = value as { body: Uint8Array; status: number }
      const bytes = new Uint8Array(2 + body.length)
      new DataView(bytes.buffer).setUint16(0, status, true)
      bytes.set(body, 2)
      return { code: Abi.backendReplies.ok, reply: bytes }
    }
    if (op === Abi.backendOps.read) {
      if (!(value instanceof Uint8Array)) throw new TypeError('bytes')
      return { code: Abi.backendReplies.ok, reply: value }
    }
    if (op === Abi.backendOps.binding) {
      const { incarnation, provider, tenant, workspace } = value as Live.Binding
      const parts = [tenant, provider, workspace, incarnation]
      return {
        code: Abi.backendReplies.ok,
        reply: encoder.encode(parts.map((p) => `${p}\0`).join('')),
      }
    }
    // An epoch and a revision cross as little-endian u32s, a reply's bytes after its revision.
    if (op === Abi.backendOps.claim) {
      const bytes = new Uint8Array(4)
      new DataView(bytes.buffer).setUint32(0, Number(value), true)
      return { code: Abi.backendReplies.ok, reply: bytes }
    }
    if (op === Abi.backendOps.execute) {
      const { bytes, revision } = value as Live.Reply
      if (!(bytes instanceof Uint8Array)) throw new TypeError('bytes')
      const out = new Uint8Array(4 + bytes.length)
      new DataView(out.buffer).setUint32(0, revision, true)
      out.set(bytes, 4)
      return { code: Abi.backendReplies.ok, reply: out }
    }
    if (op === Abi.backendOps.list) {
      const parts: number[] = []
      for (const entry of value as readonly Entry[]) {
        const bytes = encoder.encode(entry.name)
        if (!bytes.length || bytes.includes(0) || bytes.includes(47)) throw new TypeError('name')
        parts.push(kind(entry.type), ...bytes, 0)
      }
      return { code: Abi.backendReplies.ok, reply: Uint8Array.from(parts) }
    }
    if (op === Abi.backendOps.version) {
      if (value === undefined) return { code: Abi.backendReplies.notFound }
      if (typeof value !== 'string') throw new TypeError('version')
      return { code: Abi.backendReplies.ok, reply: encoder.encode(value) }
    }
    // The long form adds a flags byte, 1 for the mode and 2 for the time, then the mode and
    // the time in nanoseconds.
    if (op === Abi.backendOps.stat) {
      const { mode, mtimeMs, size, type } = value as Stat
      const long = mode !== undefined || mtimeMs !== undefined
      const bytes = new Uint8Array(long ? Abi.bounds.backendStatBytes : 9)
      const view = new DataView(bytes.buffer)
      bytes[0] = kind(type)
      view.setBigUint64(1, BigInt(size), true)
      if (long) {
        bytes[9] = (mode === undefined ? 0 : 1) | (mtimeMs === undefined ? 0 : 2)
        view.setUint32(10, mode ?? 0, true)
        view.setBigInt64(14, BigInt(Math.round((mtimeMs ?? 0) * 1e6)), true)
      }
      return { code: Abi.backendReplies.ok, reply: bytes }
    }
    return { code: Abi.backendReplies.ok }
  } catch (error) {
    return refusal(error, op)
  }
}

// Any other throw is a storage failure, or for a worker an unavailable one.
function refusal(error: unknown, op: number): Core.Backend {
  const code = (error as { code?: unknown } | null)?.code
  if (typeof code === 'string' && Object.hasOwn(failures, code)) return { code: failures[code]! }
  return {
    code:
      op >= Abi.backendOps.binding ? Abi.backendReplies.unavailable : Abi.backendReplies.storage,
  }
}

// A synchronous action runs during the guest's step and must not return a promise.
function syncTool(custom: readonly Captured[], name: string, input: string) {
  const dot = name.indexOf('.')
  const action = custom.find((tool) => tool.name === name.slice(0, dot))?.actions[
    name.slice(dot + 1)
  ]
  try {
    if (!action) throw new Error('unknown')
    const value = action(JSON.parse(input) as Json, undefined as never)
    if (value instanceof Promise) {
      value.catch(() => {})
      throw new Error('async')
    }
    const reply = JSON.stringify(value)
    if (reply === undefined) throw new Error('undefined')
    return { failed: false, reply }
  } catch (error) {
    if (error instanceof Errors.ActionError) return { failed: true, reply: error.message }
    return { failed: true }
  }
}

function host(
  options: Sources,
  custom: readonly Captured[],
  backends: readonly Backend[],
  state: Loads,
) {
  const { clock, random } = options
  return {
    ...(clock && { clock }),
    ...(random?.number && { number: random.number }),
    ...(random && { bytes: (length: number) => random.bytes(length) }),
    sync: (name: string, input: string) => syncTool(custom, name, input),
    // Bits 8 and up of the operation name the backend: `backend`, or a mount in key order.
    ...(backends.length && {
      backend: (op: number, name: string, arg: Uint8Array) => {
        const backend = backends[op >>> 8]
        if (!backend) return { code: Abi.backendReplies.storage }
        return serve(backend, state, op, name, arg)
      },
    }),
  } satisfies Core.Host
}

async function hex(text: string) {
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', encoder.encode(text)))
  return [...digest].map((byte) => byte.toString(16).padStart(2, '0')).join('')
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
  const sourced = sources(options)
  const { store, id = store ? 'default' : undefined } = options
  if (
    id !== undefined &&
    (typeof id !== 'string' ||
      !id ||
      encoder.encode(id).length > 255 ||
      !id.isWellFormed() ||
      id.includes('\0'))
  )
    throw new HostError('unsupported')
  ceiling(options.limits, { fuel: Abi.bounds.maxFuel, memoryBytes: Abi.bounds.memoryBytes })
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
  const py = tools.find((p): p is Python => p?.name === 'py')
  const custom = capture(tools)
  const counted =
    Number(!!fs) + Number(!!js) + Number(!!net) + Number(!!sh) + Number(!!py) + custom.length
  if (counted !== tools.length) throw new HostError('unsupported')
  if (sh) keys(sh, ['name'])
  if (py) keys(py, ['name'])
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
  if (js?.cells.limits !== undefined) {
    const { maxChecks = 0, memoryBytes = Abi.bounds.memoryBytes, slice = 0 } = js.cells.limits
    if (
      ![maxChecks, memoryBytes, slice].every(
        (value) => Number.isSafeInteger(value) && value >= 0,
      ) ||
      memoryBytes < 1 << 20 ||
      memoryBytes > 0xffffffff
    )
      throw cellError('invalid-policy')
  }
  if (fs) keys(fs, ['backend', 'module', 'mounts', 'name', 'root'])
  else {
    keys(options, ['clock', 'env', 'limits', 'permissions', 'random', 'tools'])
    if (options.permissions) keys(options.permissions, ['net'])
  }
  const backend = fs?.backend
  if (backend !== undefined && (store || !backend || typeof backend !== 'object'))
    throw new HostError('unsupported')
  if (fs?.root !== undefined && (!backend || typeof fs.root !== 'string'))
    throw new HostError('unsupported')
  const mounts = fs?.mounts
  if (
    mounts !== undefined &&
    (backend !== undefined ||
      !mounts ||
      typeof mounts !== 'object' ||
      Array.isArray(mounts) ||
      Object.values(mounts).some((value) => !value || typeof value !== 'object'))
  )
    throw new HostError('unsupported')
  const backends = backend ? [backend] : Object.values(mounts ?? {})
  const pending = loads()
  if (
    options.files !== undefined &&
    (!options.files || typeof options.files !== 'object' || Array.isArray(options.files))
  )
    throw new HostError('unsupported')
  const env = environment(options.env)
  // Registration order decides the order of tools in capabilities and declarations.
  const installed = [
    ...tools,
    ...(js && !tools.includes(js) ? [js] : []),
    ...(fs && !tools.includes(fs) ? [fs] : []),
  ]
  const json = JSON.stringify({
    cwd: options.cwd,
    env: Object.entries(env).map(([name, value]) => ({ name, value })),
    files: Object.entries(options.files ?? {}).map(([name, bytes]) => ({
      data: base64(typeof bytes === 'string' ? encoder.encode(bytes) : bytes),
      path: name,
    })),
    id,
    limits: options.limits ?? {},
    lite: !includeDefaults,
    permissions: options.permissions && { ...options.permissions, net: allowed },
    restore: claim,
    tools: installed.map((item) => toolJson(item, custom)),
  })
  const selection = select([...(js ? [js] : []), ...(sh ? [sh] : []), ...(py ? [py] : [])])
  const module = js?.cells.module ?? fs?.module ?? (await Core.compile(selection))
  // Only `instance` and `driver` hold the module after this, and a close clears both.
  let instance: Core.Instance | undefined = await Core.instantiate(
    module,
    host(sourced, custom, backends, pending),
  )
  const flags =
    (sourced.clock ? 1 : 0) |
    (sourced.random?.number ? 2 : 0) |
    (sourced.random ? 4 : 0) |
    (custom.some((tool) => tool.sync) ? 8 : 0) |
    (backends.length ? 16 : 0)
  let driver = store && External.open(instance, store)
  // Each read-only mount keeps its edits under its own head: the id, a unit separator, the path.
  const overlays = Object.entries(mounts ?? {}).filter(([, mount]) => !mount.write && !mount.live)
  const heads = id === undefined ? [] : [id, ...overlays.map(([path]) => `${id}\x1fmount:${path}`)]
  // A restore of a head older than the journal adopts the legacy journal's head once.
  const legacy = id === undefined ? [] : [`\0net:${await hex(id)}`]
  const owner = await (async (core: Core.Instance, driver: External.Driver | undefined) => {
    if (!driver)
      return core.handle((out) =>
        core.with([json], (text) => core.exports.zembed_wasm_open(text, 1, flags, 0, out)),
      )
    await driver.refresh(...heads, ...legacy)
    // A restore reads each block it misses, then opens again.
    while (true) {
      const opened = core.handle((out) =>
        core.with([json], (text) => core.exports.zembed_wasm_open(text, 1, flags, driver.raw, out)),
      )
      if (Abi.statuses[opened.status] === 'gap' && (await driver.fill())) continue
      if (!opened.status) await driver.flush()
      return opened
    }
  })(instance, driver)
  check(owner.status)
  const machine: Machine = {
    controller: new AbortController(),
    // A closed sandbox drops its instance, so views it handed out retain no memory.
    get core() {
      if (!instance) throw new HostError('closed')
      return instance
    },
    drivers: new Set(),
    files: !!fs,
    heads,
    js: !!js,
    loads: pending,
    python: !!py,
    shell: !!sh,
    get store() {
      return driver
    },
    tools: custom,
    transport: net?.transport,
  }
  const handle = wrap(machine, owner.handle, machine.controller.signal)
  // A closed sandbox drops answers that land later.
  pending.answer = (op, name, arg, answer) => {
    if (!instance) return
    const { code, reply = new Uint8Array() } = answer
    instance.with([name, arg, reply], (path, bytes, data) =>
      instance!.exports.zembed_backend_answer(handle.raw, op, path, bytes, code, data),
    )
  }
  const root = view(handle)
  // Calls admitted before the close finish first, and later calls refuse.
  async function close() {
    if (machine.controller.signal.aborted) return
    machine.controller.abort()
    for (const wake of machine.drivers) wake()
    try {
      await driver?.close()
    } finally {
      instance?.exports.zembed_sandbox_close(handle.raw)
      instance = undefined
      driver = undefined
    }
  }
  // Each repository pins its commit, loads its file list and preloads before create returns.
  if (backends.some(({ repository }) => repository))
    await pended(machine, () => call(machine, () => fsCall(handle, 'prepare', {}))).catch(
      async (error: unknown) => {
        await close()
        throw error
      },
    )
  return {
    ...root,
    ...(id === undefined ? {} : { id }),
    [Symbol.asyncDispose]: close,
    close,
    ...(root.js && { js: { ...root.js, ...cells(handle) } }),
    net: receipts(machine, handle),
    ...(root.py && { py: { ...root.py, ...scripts(handle, 'py') } }),
    ...(root.sh && { sh: { ...root.sh, ...scripts(handle, 'sh') } }),
  }
}

/**
 * The sandbox spec version this build implements and each checkpoint records. It changes only
 * with behavior a guest or host observes. A restore refuses a checkpoint of another version
 * with `Errors.IncompatibleError`.
 * @example
 * ```ts
 * // Label a stored checkpoint with the version that wrote it.
 * import { Sandbox } from 'zembed'
 *
 * console.log(Sandbox.specVersion) // 7
 * ```
 */
export const specVersion: number = Abi.bounds.specVersion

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

function environment(input: create.Options['env'] = {}): Readonly<Record<string, string>> {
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
    | 'busy'
    | 'closed'
    | 'conflict'
    | 'corrupt'
    | 'cross-device'
    | 'denied'
    | 'fenced'
    | 'gap'
    | 'invalid'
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
    | 'pending'
    | 'retired'
    | 'storage'
    | 'syntax'
    | 'unavailable'
    | 'uncertain'
    | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Sandbox.HostError'

  constructor(code: HostError['code']) {
    super(code)
    this.code = code
  }
}
