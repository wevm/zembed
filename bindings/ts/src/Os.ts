/// <reference lib="esnext.disposable" preserve="true" />
/** Scope commands, private files, shell, Python and JavaScript to one owner. @module */
import type { Cells, Output, Tool } from './Cell.js'
import type { Commands } from './Command.js'
import * as Errors from './Errors.js'
import type { Bytes, Files, Permissions as FilePermissions } from './Files.js'
import type { Branch, Owner } from './Forks.js'
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import type * as Volume from './internal/Files.js'
import type * as Jobs from './internal/Jobs.js'
import * as Live from './internal/Mount.js'
import type * as Network from './internal/Net.js'
import * as Policy from './internal/Policy.js'
import type * as PythonHost from './internal/Python.js'
import * as Mount from './Mount.js'
import type * as Net from './Net.js'
import type {
  Command,
  Filesystem,
  JavaScript,
  Network as Utility,
  Python,
  Shell as ShellProgram,
} from './programs/index.js'
import type { Shell } from './Shell.js'

/** Effective grants for this view. */
export type Capabilities = {
  /** Installed command names, absent on machines without commands. */
  readonly commands?: readonly string[]
  /** Names of the host calls available to this view. */
  readonly hostTools: readonly string[]
  /** Interpreters this view can run. */
  readonly languages: readonly ('js' | 'py' | 'sh')[]
  /** Effective hosts and methods for this view. */
  readonly net: Net.Capabilities
}

/** One fresh JavaScript module. */
export type Exec = Omit<Scope, 'cwd' | 'mount' | 'permissions'> & {
  /**
   * Enable `tools.fetch(url)` for GET only on this fresh run. It returns response bytes as numbers.
   * Grant one exchange within ten seconds. Supply up to 240 printable ASCII characters.
   * Exclude double quotes and backslashes. Never reuse an identifier for another run.
   * The journal identifies each call by `JSON.stringify([networkId, callId])`.
   */
  networkId?: string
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
  /** Shared transfer budget for a job and its descendants. @default 67108864 */
  ioBytes?: number
  /** Job memory or guest heap. JavaScript requires at least 2 MiB. @default 67108864 */
  memoryBytes?: number
  /** Absolute ceiling on fresh HTTPS hops across this owner's views, up to 2^32-1. @default 1024 */
  networkRequests?: number
  /** Bytes to retain per command output stream. @default 65536 */
  outputBytes?: number
  /** Capacity of each pipe in a job, in bytes. @default 4096 */
  pipeBytes?: number
  /** Job timer ceiling in milliseconds, from zero through one day. @default 86400000 */
  timerMs?: number
}

/** Only the owner can close the machine. */
export type Os<name extends Name = Defaults> = View<name> & {
  /** Close the machine when an `await using` declaration leaves scope. */
  [Symbol.asyncDispose](): Promise<void>
  /** Stop active runs and invalidate all views. Safe to call again. */
  close(): Promise<void>
  /** The stored machine name, absent on a volatile machine. */
  readonly id?: string
} & Pick<{ readonly js: Cells }, Extract<name, 'js'>> &
  ('fs' extends name ? Owner : {})

/** Omitted fields in an explicit object grant nothing. */
export type Permissions = FilePermissions & {
  /** Allow command jobs to wait on timers. @default false */
  clock?: boolean
  /** Exact lowercase HTTPS hostnames. @default [] */
  net?: readonly string[]
}

/** Inputs common to Python source and command invocations. */
export type PythonInput = {
  /** Positive fuel units within the view's ceiling. @default 10000000 */
  fuel?: number
  /** Optional packages to enable for this invocation only. @default [] */
  packages?: readonly string[]
  /** Standard input. @default '' */
  stdin?: string
}

/** Captured streams and exit status from one embedded Python invocation. */
export type PythonResult = {
  /** Zero on success. */
  readonly code: number
  /** Diagnostic output. */
  readonly stderr: string
  /** Standard output. */
  readonly stdout: string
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
  /** Absolute private directory for relative paths. */
  cwd?: string
  /** Inherit omitted ceilings individually. */
  limits?: Limits
  /** Replace live grants without expanding them or changing the worker. */
  mount?: Mount.Grants
  /** Replace clock, file and network grants. An empty object denies all three. */
  permissions?: Permissions
  /** Keep only these programs, including shell utilities. Omit to inherit or pass `[]` for none. */
  programs?: readonly string[]
  /** Keep only these host tools. Omit to inherit, or pass `[]` to disable all. */
  tools?: readonly string[]
}

type Defaults = 'fs' | 'js'
type Pair<A, B> = [] | [A] | [B] | [A, B] | [B, A]
type Remaining<A, B, C> = [] | [A, ...Pair<B, C>] | [B, ...Pair<A, C>] | [C, ...Pair<A, B>]
type Builtins =
  | readonly []
  | readonly [Filesystem, ...Remaining<JavaScript, Python, ShellProgram>]
  | readonly [JavaScript, ...Remaining<Filesystem, Python, ShellProgram>]
  | readonly [Python, ...Remaining<Filesystem, JavaScript, ShellProgram>]
  | readonly [ShellProgram, ...Remaining<Filesystem, JavaScript, Python>]
type Programs = readonly (Command | Filesystem | JavaScript | Python | ShellProgram | Utility)[]
type Valid<P extends Programs> =
  Extract<P[number], Command | Utility> extends never ? Builtins : Programs
type Namespace<T> = T extends Command | Utility
  ? 'command'
  : T extends ShellProgram
    ? 'command' | 'sh'
    : T extends { name: infer N extends Name }
      ? N
      : never
type Name = keyof Namespaces
type Namespaces = {
  /** Commands run only by registration, without access to guest tools. */
  readonly command: Commands
  /** Private files without a JavaScript interpreter. */
  readonly fs: Files
  /** Each call starts with fresh globals, zero clocks and the same non-secret random seed. */
  readonly js: {
    /** Reject invalid requests before dispatch. Guest failures return receipts. */
    exec(options: Exec): Promise<Result>
  }
  /** Run a fresh embedded Python interpreter with only this view's private files. */
  readonly py: {
    /** Run an argument vector starting with python or python3, without a shell. */
    command(options: PythonInput & { argv: readonly string[] }): Promise<PythonResult>
    /** Run source as python3 -c followed by the optional arguments. */
    exec(options: PythonInput & { args?: readonly string[]; source: string }): Promise<PythonResult>
  }
  /** Embedded scripts share the current view's private volume and ceilings. */
  readonly sh: Shell
}

/** A view holds no owner operations. */
export type View<name extends Name = Defaults> = Pick<Namespaces, name> &
  Pick<
    {
      /** Claim the live workspace for this view. A new claim fences all earlier sessions. */
      mount(): Promise<Mount.Session>
    },
    'fs' extends name ? 'mount' : never
  > & {
    /** Effective authority, independent of mutable caller input. */
    readonly capabilities: Capabilities
    /** Send bounded requests through the owner's explicit transport only. */
    readonly net: Net.Net
    /** Return a narrower view or throw `HostError` on expansion. */
    scope(options: Scope): View<name>
  }

type Grants = {
  capabilities: Capabilities
  clock: boolean
  files?: Volume.View
  fs: boolean
  limits: Required<Limits>
  mount?: Mount.Options
  readTmp: boolean
  shell?: readonly string[] | null
  writeTmp: boolean
}
type Machine = {
  controller: AbortController
  engine: Awaited<ReturnType<typeof Engine.create>> | undefined
  fs: boolean
  guard?: Awaited<ReturnType<typeof Live.create>>
  jobs?: Awaited<ReturnType<typeof Jobs.create>>
  network?: Awaited<ReturnType<typeof Network.create>>
  python?: Awaited<ReturnType<typeof PythonHost.create>>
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

function names<T extends string>(input: readonly T[], allowed: (name: T) => boolean) {
  if (!Array.isArray(input)) throw new HostError('unsupported')
  const grant = [...input]
  if (
    grant.some((name) => typeof name !== 'string' || !name) ||
    new Set(grant).size !== grant.length
  )
    throw new HostError('unsupported')
  if (!grant.every(allowed)) throw new HostError('denied')
  return Object.freeze(grant)
}

// A command's /tmp belongs to its job, never to the workspace volume.
function workspace<T extends { permissions?: Permissions }>(options: T, grants: Grants): T {
  if (options.permissions === undefined) return options
  keys(options.permissions, ['clock', 'net', 'read', 'write'])
  const { read = [], write = [] } = options.permissions
  if (!Array.isArray(read) || !Array.isArray(write)) throw new HostError('unsupported')
  const readTmp = read.includes('/tmp')
  const writeTmp = write.includes('/tmp')
  if ((readTmp && !grants.readTmp) || (writeTmp && !grants.writeTmp)) throw new HostError('denied')
  grants.readTmp = readTmp
  grants.writeTmp = writeTmp
  const permissions = {
    read: read.filter((root) => root !== '/tmp'),
    write: write.filter((root) => root !== '/tmp'),
  }
  if (
    !grants.fs &&
    grants.shell === undefined &&
    (permissions.read.length || permissions.write.length)
  )
    throw new HostError('denied')
  return { ...options, permissions }
}

function network(hosts: readonly string[], methods: readonly Net.Method[]): Net.Capabilities {
  if (hosts.length > 256) throw new HostError('limit')
  for (const host of hosts) {
    if (
      host.length > 253 ||
      !/(?:^|\.)[a-z][^.]*$/.test(host) ||
      host.split('.').some((label) => !/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(label))
    )
      throw new HostError('unsupported')
  }
  return Object.freeze({ hosts, methods: hosts.length ? methods : Object.freeze([]) })
}

function clock(permissions: Permissions | undefined) {
  const { clock = false } = permissions ?? {}
  if (typeof clock !== 'boolean') throw new HostError('unsupported')
  return clock
}

function restrict(base: Grants, options: Scope): Grants {
  const { limits, permissions, programs, tools } = options
  const next = { ...base }
  if (programs !== undefined || tools !== undefined || permissions !== undefined) {
    const { commands, hostTools, languages, net } = base.capabilities
    if (permissions !== undefined) {
      keys(permissions, base.fs || commands ? ['clock', 'net', 'read', 'write'] : ['clock', 'net'])
      next.clock = clock(permissions)
      if (next.clock && !base.clock) throw new HostError('denied')
    }
    const hosts =
      permissions === undefined
        ? net.hosts
        : names(permissions.net === undefined ? [] : permissions.net, (name) =>
            net.hosts.includes(name),
          )
    const callbacks =
      tools === undefined ? hostTools : names(tools, (name) => hostTools.includes(name))
    const utility = (name: string) =>
      languages.includes('sh') && (base.shell?.includes(name) ?? base.files!.registered(name))
    const selected =
      programs === undefined
        ? undefined
        : names(programs, (name) => {
            if (name === 'fs') return base.fs
            if (name === 'js' || name === 'py' || name === 'sh') return languages.includes(name)
            return commands?.includes(name) || utility(name)
          })
    if (selected) {
      next.fs = selected.includes('fs')
      if (base.shell !== undefined)
        next.shell = selected.filter((name) => name === 'sh' || utility(name))
    }
    next.capabilities = Object.freeze({
      ...(commands && {
        commands: selected
          ? Object.freeze(commands.filter((name) => selected.includes(name)))
          : commands,
      }),
      hostTools:
        !hosts.length && net.methods.includes('GET')
          ? Object.freeze(callbacks.filter((name) => name !== 'fetch'))
          : callbacks,
      languages: selected
        ? Object.freeze(languages.filter((name) => selected.includes(name)))
        : languages,
      net: hosts === net.hosts ? net : network(hosts, net.methods),
    })
  }
  if (limits === undefined) return next
  const fields = [
    'fuel',
    'ioBytes',
    'memoryBytes',
    'networkRequests',
    'outputBytes',
    'pipeBytes',
    'timerMs',
  ] as const
  keys(limits, fields)
  next.limits = { ...base.limits }
  for (const field of fields) {
    const value = limits[field]
    if (value === undefined) continue
    if (!Number.isSafeInteger(value) || value < 0 || value > base.limits[field])
      throw new HostError('limit')
    next.limits[field] = value
  }
  if (!next.limits.fuel || !next.limits.pipeBytes) throw new HostError('limit')
  if (next.capabilities.languages.length && next.limits.memoryBytes < 2 << 20)
    throw new HostError('limit')
  return next
}

function rights(input: Mount.Grants, base?: Mount.Grants) {
  const fields = ['list', 'read', 'remove', 'write'] as const
  keys(input, ['maxBytes', ...fields])
  const { list = false, maxBytes, read = false, remove = false, write = false } = input
  const grants = { list, maxBytes, read, remove, write }
  for (const field of fields) {
    if (typeof grants[field] !== 'boolean') throw new HostError('unsupported')
    if (base && grants[field] && !base[field]) throw new HostError('denied')
  }
  if (!Number.isInteger(maxBytes) || maxBytes <= 0 || maxBytes > (base?.maxBytes ?? 16 << 20))
    throw new HostError('limit')
  return Object.freeze(grants)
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
  net: Net.Net
  scope(options: Scope): Installed
}

function transport(machine: Machine, grants: Grants): Net.Net {
  return Object.freeze<Net.Net>({
    async request(options) {
      if (machine.controller.signal.aborted) throw new HostError('closed')
      const access = grants.capabilities.net
      if (!access.hosts.length) throw new HostError('denied')
      if (!grants.limits.networkRequests || !grants.limits.ioBytes) throw new HostError('limit')
      if (!machine.network) throw new HostError('unsupported')
      return machine.network.request(grants, options)
    },
  })
}

function view(machine: Machine, grants: Grants): Installed {
  const net = transport(machine, grants)
  const allowed = grants.capabilities.languages.includes('py')
  const files = grants.fs && grants.files?.fs
  const py = machine.python?.({
    allowed,
    files: files
      ? { appendFile: files.appendFile, readFile: files.readFile, writeFile: files.writeFile }
      : undefined,
    fuel: grants.limits.fuel,
    memoryBytes: grants.limits.memoryBytes,
    signal: machine.controller.signal,
  })

  async function mount() {
    if (machine.controller.signal.aborted) throw new Mount.MountError('closed')
    if (!grants.mount || !machine.guard) throw new Mount.MountError('denied')
    return Live.claim(grants.mount, {
      check: machine.guard.check,
      checkReply: machine.guard.checkReply,
      signal: machine.controller.signal,
    })
  }

  return {
    capabilities: grants.capabilities,
    ...(machine.jobs && {
      command: machine.jobs.view({
        capabilities: grants.capabilities,
        clock: grants.clock,
        ...(grants.files && { files: grants.files }),
        limits: grants.limits,
        net,
        readTmp: grants.readTmp,
        writeTmp: grants.writeTmp,
      }),
    }),
    ...(machine.fs &&
      grants.files && {
        fs: grants.fs ? grants.files.fs : grants.files.scope({ permissions: {} }).fs,
        mount,
      }),
    net,
    ...(machine.engine && {
      js: {
        exec: async (options: Exec) => {
          if (!machine.engine) throw new HostError('closed')
          keys(options, ['limits', 'networkId', 'programs', 'signal', 'source', 'tools'])
          if (typeof options.source !== 'string') throw new HostError('unsupported')
          const { networkId } = options
          if (networkId !== undefined && typeof networkId !== 'string')
            throw new HostError('invalid')
          const run = restrict(grants, options)
          return exec(machine, {
            ...run,
            fetch: networkId
              ? machine.network?.guest(transport(machine, run), networkId)
              : undefined,
            source: options.source,
            signal: options.signal,
          })
        },
      },
    }),
    ...(py && { py: py.direct }),
    ...(grants.files &&
      grants.shell !== undefined && {
        sh: grants.files.shell({
          files: grants.fs,
          limits: grants.limits,
          ...(grants.fs &&
            grants.mount &&
            machine.guard && {
              live: {
                binding: grants.mount.binding,
                check: machine.guard.check,
                claim: mount,
                grants: grants.mount.grants,
              },
            }),
          programs: grants.shell,
          ...(py && { python: allowed ? py.shell : null }),
        }),
      }),
    scope(options) {
      if (machine.controller.signal.aborted) throw new HostError('closed')
      keys(options, [
        ...(grants.files ? ['cwd'] : []),
        ...(machine.fs ? ['mount'] : []),
        'permissions',
        'limits',
        'programs',
        'tools',
      ])
      const next = restrict(grants, options)
      const access = machine.jobs ? workspace(options, next) : options
      if (!next.fs) delete next.mount
      if (options.mount !== undefined) {
        if (!next.mount) throw new HostError('denied')
        next.mount = { ...next.mount, grants: rights(options.mount, next.mount.grants) }
      }
      if (grants.files) {
        if (!grants.fs && grants.shell === undefined && options.cwd !== undefined)
          throw new HostError('denied')
        next.files = grants.files.scope(access)
      }
      return view(machine, next)
    },
  }
}

async function exec(
  machine: Machine,
  options: Grants & { fetch: Tool | undefined; source: string; signal: AbortSignal | undefined },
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
            (event.type === 'tool' &&
              (!capabilities.hostTools.includes(event.name) ||
                (event.name === 'fetch' && !options.fetch && !Object.hasOwn(tools, 'fetch'))))
          )
            throw new HostError('denied')
        },
        onLimit,
        signal,
        source,
        tools: options.fetch ? { ...tools, fetch: options.fetch } : tools,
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
 *
 * const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
 * console.log(result.output)
 * ```
 */
export function create<const P extends Programs = readonly []>(
  options?: create.Options<P>,
): Promise<Os<Defaults | Namespace<P[number]>>>
export function create(options: create.Options = {}) {
  return install(options, true)
}

/**
 * Install only explicit programs. The `zembed/lite` entry exports this as `Os.create`.
 * @example
 * ```ts
 * // Open a private volume without loading JavaScript.
 * import { Os } from 'zembed/lite'
 * import { fs } from 'zembed/programs'
 *
 * await using os = await Os.create({ programs: [fs()] })
 *
 * await os.fs.writeText({ path: 'log', text: 'ready' })
 * console.log((await os.fs.readText({ path: 'log' })).text)
 * ```
 */
export function createLite(options?: createLite.Options<readonly []>): Promise<Os<never>>
export function createLite<const P extends Programs>(
  options: createLite.Options<P>,
): Promise<Os<Namespace<P[number]>>>
export function createLite(options: create.Options = {}) {
  return install(options, false)
}

/** Explicit registration options. */
export declare namespace createLite {
  /** Shell utilities can use a private workspace without exposing the filesystem namespace. */
  type Options<P extends Programs = Programs> = Pick<create.Options, 'host' | 'limits'> &
    (P extends readonly [] ? { programs?: P } : { programs: P & Valid<P> }) &
    ('fs' extends Namespace<P[number]> ? FileOptions : {}) &
    ('sh' extends Namespace<P[number]> ? Pick<FileOptions, 'cwd' | 'files'> : {}) &
    (Extract<Namespace<P[number]>, 'command' | 'fs'> extends never
      ? { permissions?: Pick<Permissions, 'clock' | 'net'> }
      : Pick<FileOptions, 'permissions'>)
}

function registry(programs: Programs, includeDefaults: boolean) {
  if (!Array.isArray(programs)) throw new HostError('unsupported')
  const commands = new Map<string, Command['run'] | 'network'>()
  let fs: Filesystem | undefined
  let js: JavaScript | undefined
  let py: Python | undefined
  let sh: ShellProgram | undefined
  let shellIndex: number | undefined
  for (const program of programs) {
    if (!program || typeof program !== 'object') throw new HostError('unsupported')
    if ('kind' in program) {
      keys(program, ['kind', 'name'])
      const { kind, name } = program
      if (kind !== 'network' || !['curl', 'git', 'wget'].includes(name) || commands.has(name))
        throw new HostError('unsupported')
      commands.set(name, kind)
    } else if ('run' in program) {
      keys(program, ['name', 'run'])
      const { name, run } = program
      if (
        typeof name !== 'string' ||
        !name ||
        !name.isWellFormed() ||
        typeof run !== 'function' ||
        name === 'js' ||
        name === 'fs' ||
        name === 'py' ||
        name === 'sh' ||
        commands.has(name)
      )
        throw new HostError('unsupported')
      commands.set(name, run)
    } else if (program.name === 'fs' && !fs) fs = program
    else if (program.name === 'js' && !js) js = program
    else if (program.name === 'py' && !py) py = program
    else if (program.name === 'sh' && !sh) {
      sh = program
      shellIndex = commands.size
    } else throw new HostError('unsupported')
  }
  if (includeDefaults) {
    js ??= { cells: {}, name: 'js', tools: {} }
    fs ??= { name: 'fs' }
  }
  return { commands, fs, js, py, sh, shellIndex }
}

/**
 * Verify and claim private files and edit receipts. JavaScript starts fresh.
 * @example
 * ```ts
 * // Read a file from a previous machine.
 * import { Os } from 'zembed'
 * import { memory } from 'zembed/stores'
 *
 * const store = memory()
 * await using os = await Os.create({ store })
 *
 * await os.fs.writeText({ path: 'log', text: 'ready' })
 *
 * await using next = await Os.restore({ store })
 * console.log((await next.fs.readText({ path: 'log' })).text)
 * ```
 */
export async function restore(options: restore.Options): Promise<Os> {
  return (await install(options, true, true)) as Os
}

/** Restore never seeds files or creates a missing machine. */
export declare namespace restore {
  /** Use the same grants and initial directory as at creation. */
  type Options = Omit<
    create.Options<readonly (Filesystem | JavaScript)[]>,
    'files' | 'host' | 'mounts'
  > & { store: Store }
}

/**
 * Claim an existing machine with an explicit filesystem registration.
 * @example
 * ```ts
 * // Restore a private volume without an interpreter.
 * import { Os } from 'zembed/lite'
 * import { fs } from 'zembed/programs'
 * import { memory } from 'zembed/stores'
 *
 * const store = memory()
 * await using os = await Os.create({ programs: [fs()], store })
 *
 * await os.fs.writeText({ path: 'log', text: 'ready' })
 *
 * await using next = await Os.restore({ programs: [fs()], store })
 * console.log((await next.fs.readText({ path: 'log' })).text)
 * ```
 */
export function restoreLite<
  const P extends
    | readonly [Filesystem]
    | readonly [Filesystem, JavaScript]
    | readonly [JavaScript, Filesystem],
>(options: restore.Options & { programs: P }): Promise<Os<P[number]['name']>>
export function restoreLite(options: restore.Options) {
  return install(options, false, true)
}

async function install(options: create.Options, includeDefaults: boolean, claim = false) {
  keys(options, [
    'cwd',
    'files',
    'host',
    'id',
    'limits',
    'mounts',
    'permissions',
    'programs',
    'store',
  ])
  const { store, id = store ? 'default' : undefined } = options
  if (
    (claim && options.files !== undefined) ||
    (!store && (claim || 'id' in options || 'store' in options))
  )
    throw new HostError('unsupported')
  const { programs = [] } = options
  const { commands, fs, js, py, sh, shellIndex } = registry(programs, includeDefaults)
  if (store) {
    // Only the filesystem queue can publish a stored proposal and its receipts.
    if (
      !fs ||
      sh ||
      py ||
      commands.size ||
      options.host !== undefined ||
      options.mounts !== undefined
    )
      throw new HostError('unsupported')
    if (options.permissions !== undefined) keys(options.permissions, ['read', 'write'])
  }
  if (js) keys(js, ['cells', 'name', 'tools'])
  if (py) keys(py, ['module', 'name'])
  if (sh) keys(sh, ['name'])
  if (fs) keys(fs, ['module', 'name'])
  else if (!sh) {
    keys(options, ['host', 'limits', 'permissions', 'programs'])
    if (!commands.size && options.permissions !== undefined)
      keys(options.permissions, ['clock', 'net'])
  }
  const hosts = options.permissions?.net === undefined ? [] : options.permissions.net
  const host = options.host && {
    ...options.host,
    methods: names(options.host.methods, (method) =>
      ['GET', 'HEAD', 'POST', 'PUT'].includes(method),
    ),
  }
  const net = network(
    names(hosts, () => true),
    host?.methods ?? Object.freeze([]),
  )
  const tools = { ...js?.tools }
  const guest = js && net.methods.includes('GET')
  if (host && Object.hasOwn(tools, 'fetch')) throw new HostError('unsupported')
  for (const [name, handler] of Object.entries(tools)) {
    if (!name || typeof handler !== 'function') throw new HostError('unsupported')
  }
  const languages: ('js' | 'py' | 'sh')[] = []
  if (js) languages.push('js')
  if (py) languages.push('py')
  if (sh) languages.push('sh')
  const grants = restrict(
    {
      capabilities: Object.freeze({
        hostTools: Object.freeze(guest ? [...Object.keys(tools), 'fetch'] : Object.keys(tools)),
        languages: Object.freeze(languages),
        net,
      }),
      clock: clock(options.permissions),
      fs: !!fs,
      limits: {
        fuel: 10_000_000_000,
        ioBytes: 64 << 20,
        memoryBytes: 64 << 20,
        networkRequests: options.limits?.networkRequests === undefined ? 1024 : 0xffffffff,
        outputBytes: 65536,
        pipeBytes: 4096,
        timerMs: 86_400_000,
      },
      readTmp: true,
      ...(sh && { shell: null }),
      writeTmp: true,
    },
    options.limits === undefined ? {} : { limits: options.limits },
  )
  const machine: Machine = { controller: new AbortController(), engine: undefined, fs: !!fs, tools }
  // Snapshot grants and seed bytes before any program can suspend creation.
  const { mounts, ...access } = commands.size || sh ? workspace(options, grants) : options
  if (mounts !== undefined) {
    if (!fs || !mounts || typeof mounts !== 'object' || Array.isArray(mounts))
      throw new HostError('unsupported')
    const roots = Reflect.ownKeys(mounts)
    if (roots.length !== 1 || roots[0] !== '/w') throw new HostError('unsupported')
    grants.mount = registration(mounts['/w'])
  }
  const input =
    (fs || sh) &&
    structuredClone({ ...access, host: undefined, programs: undefined, store: undefined })
  const image = py?.module
  if (grants.mount) machine.guard = await Live.create()
  if (js) machine.engine = await openEngine(machine, js, grants)
  if (commands.size || sh) {
    machine.jobs = await (await import('./internal/Jobs.js')).create(commands, shellIndex)
    grants.capabilities = Object.freeze({ ...grants.capabilities, commands: machine.jobs.names })
  }
  if (py) machine.python = await (await import('./internal/Python.js')).create(image)
  if (host)
    machine.network = await (
      await import('./internal/Net.js')
    ).create(host, machine.controller.signal)
  const volume =
    input &&
    (await (
      await import('./internal/Files.js')
    ).create({ ...input, ...fs, claim, id, shell: !!sh, store }))
  if (volume) grants.files = volume.view
  if (sh && volume) {
    try {
      for (const name of commands.keys())
        if (volume.view.registered(name)) throw new HostError('unsupported')
    } catch (error) {
      await volume.close()
      throw error
    }
  }
  const root = view(machine, grants)
  async function close() {
    machine.engine = undefined
    machine.guard?.close()
    delete machine.network
    machine.controller.abort()
    await Promise.all([machine.jobs?.close(), volume?.close()])
  }
  return {
    ...root,
    ...(id === undefined ? {} : { id }),
    [Symbol.asyncDispose]: close,
    close,
    ...(fs && volume && forks(volume, grants.limits)),
    ...(root.js && { js: { ...root.js, ...cells(machine, grants) } }),
  }
}

function forks(volume: Awaited<ReturnType<typeof Volume.create>>, limits: Required<Limits>): Owner {
  return {
    apply: volume.apply,
    async fork() {
      const branch = await volume.fork()
      const controller = new AbortController()
      const root = view(
        { controller, engine: undefined, fs: true, tools: {} },
        {
          capabilities: Object.freeze({
            hostTools: Object.freeze([]),
            languages: Object.freeze([]),
            net: network(Object.freeze([]), []),
          }),
          clock: false,
          files: branch.view,
          fs: true,
          limits: { ...limits, networkRequests: 0 },
          readTmp: false,
          writeTmp: false,
        },
      )
      async function close() {
        branch.close()
        controller.abort()
      }
      return {
        ...root,
        [Symbol.asyncDispose]: close,
        close,
        diff: branch.diff,
      } as Branch
    },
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

/** Immutable content addressed by SHA-256. */
export type Block = {
  /** Owned bytes. */
  data: Uint8Array
  /** Raw 32-byte digest. */
  digest: Uint8Array
}

/** One trusted tenant. Never pass this capability to a guest. */
export type Store = {
  /**
   * Compare the token and exact head bytes in the transaction that installs the final batch,
   * head and witness. Two nulls require absence. A reused token with different bytes conflicts.
   */
  compareExchangeHead(
    options: { blocks: readonly Block[]; head: Uint8Array; id: string } & (
      | { expected: null; expectedHead: null }
      | { expected: string; expectedHead: Uint8Array }
    ),
  ): Promise<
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
  /** Select a stored machine by name. @default 'default' */
  id?: string
  /** Register exactly one live root. Private file permissions never grant access. */
  mounts?: {
    /** Worker, binding and grants for the live workspace. */
    readonly '/w': Mount.Options
  }
  /** File access defaults to private reads and writes. List `/tmp` for job scratch access. */
  permissions?: Permissions
  /** Keep files and edit receipts. Only fs and fresh JavaScript support a store. */
  store?: Store
}

/** Creation options. */
export declare namespace create {
  /** Register each program at most once. */
  type Options<P extends Programs = Programs> = FileOptions & {
    /** Install one explicit HTTPS transport and durable journal. Grants no access by itself. */
    host?: Net.Host
    /** Set ceilings for every run on this machine. */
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
    | 'cancelled'
    | 'closed'
    | 'conflict'
    | 'corrupt'
    | 'denied'
    | 'gap'
    | 'invalid'
    | 'invalid-path'
    | 'invalid-range'
    | 'invalid-text'
    | 'limit'
    | 'mismatch'
    | 'not-found'
    | 'ownership-lost'
    | 'redirect'
    | 'retired'
    | 'storage'
    | 'syntax'
    | 'timeout'
    | 'transport'
    | 'uncertain'
    | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Os.HostError'

  constructor(code: HostError['code']) {
    super(code)
    this.code = code
  }
}
