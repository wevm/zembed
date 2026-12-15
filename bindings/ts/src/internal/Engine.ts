/**
 * Owns wasm handles, temporary arguments and the last stop of each live cell.
 * @module
 */
import * as Errors from '../Errors.js'
import type { Call, Cell, CellEvent, Cells, exec, Json, Session, spawn, State } from '../Cell.js'
import * as Driver from './Driver.js'
import * as Policy from './Policy.js'
import * as Report from './Report.js'
import * as Wasm from './Wasm.js'

const decoder = new TextDecoder()
const encoder = new TextEncoder()
const memoryBytes = 64 << 20
const maxChecks = 1_000_000

function limit(value: number, max = Number.MAX_SAFE_INTEGER) {
  if (!Number.isSafeInteger(value) || value < 0 || value > max)
    throw new Errors.HostError('invalid-limit', 'Invalid cell limit.')
  return value
}

function serialize(value: Json) {
  const json = JSON.stringify(value)
  if (json === undefined) throw new Errors.HostError('invalid-json', 'Expected a JSON value.')
  return json
}

// Handles, then names and bytes together. The cell decodes each handle in its own heap.
const maxHandles = 256
const maxBytes = 8 << 20

function base64(bytes: Uint8Array) {
  let binary = ''
  for (let i = 0; i < bytes.length; i += 0x8000)
    binary += String.fromCharCode(...bytes.subarray(i, i + 0x8000))
  return btoa(binary)
}

function handles(input: spawn.Options['bytes']) {
  if (input === undefined) return undefined
  if (!input || typeof input !== 'object' || Array.isArray(input))
    throw new Errors.HostError('invalid-policy', 'Expected named byte arrays.')
  const entries = Object.entries(input)
  if (entries.length > maxHandles)
    throw new Errors.HostError('invalid-limit', 'A cell takes at most 256 byte handles.')
  const result: Record<string, string> = {}
  let total = 0
  for (const [name, bytes] of entries) {
    if (!(bytes instanceof Uint8Array))
      throw new Errors.HostError('invalid-policy', 'Expected named byte arrays.')
    total += encoder.encode(name).length + bytes.length
    if (total > maxBytes) throw new Errors.HostError('invalid-limit', 'Cell bytes exceed 8 MiB.')
    result[name] = base64(bytes)
  }
  return result
}

/**
 * Decode the base64 byte handles a guest passes to its child's `js.exec`.
 * `inputs` then applies the same bounds as a host call.
 */
export function guestBytes(input: Json | undefined) {
  if (input === undefined) return undefined
  if (!input || typeof input !== 'object' || Array.isArray(input))
    throw new Errors.HostError('invalid-policy', 'Expected named byte arrays.')
  const result: Record<string, Uint8Array> = {}
  for (const [name, text] of Object.entries(input)) {
    if (typeof text !== 'string')
      throw new Errors.HostError('invalid-policy', 'Expected named byte arrays.')
    const binary = (() => {
      try {
        return atob(text)
      } catch {
        throw new Errors.HostError('invalid-policy', 'Expected base64 byte handles.')
      }
    })()
    const bytes = new Uint8Array(binary.length)
    for (let at = 0; at < binary.length; at++) bytes[at] = binary.charCodeAt(at)
    result[name] = bytes
  }
  return result
}

/**
 * Validate one cell's context and byte handles and encode them for its init JSON.
 * Fresh runs, manual cells and sessions share these bounds.
 */
export function inputs(options: Pick<spawn.Options, 'bytes' | 'context'>) {
  const attached = options.context === undefined ? undefined : serialize(options.context)
  if (attached !== undefined && encoder.encode(attached).length > 1 << 20)
    throw new Errors.HostError('invalid-limit', 'Cell context exceeds 1 MiB.')
  return { bytes: handles(options.bytes), context: options.context }
}

function argument(
  wasm: Wasm.Exports,
  options: { bytes: Uint8Array; use: (ptr: number, len: number) => number },
) {
  const { bytes, use } = options
  const len = limit(bytes.length, 0xffffffff)
  const ptr = wasm.zcc_allocate(len) >>> 0
  if (!ptr) throw new Errors.HostError('out-of-memory', 'Cannot allocate a cell argument.')
  try {
    new Uint8Array(wasm.memory.buffer, ptr, len).set(bytes)
    return use(ptr, len)
  } finally {
    wasm.zcc_free(ptr, len)
  }
}

function snapshot(wasm: Wasm.Exports, handle: number) {
  const packed = wasm.zcc_snapshot(handle)
  if (!packed) throw new Errors.HostError('invalid-snapshot', 'Cannot snapshot this cell.')
  const ptr = Number(packed & 0xffffffffn)
  const len = Number(packed >> 32n)
  try {
    return new Uint8Array(wasm.memory.buffer, ptr, len).slice()
  } finally {
    wasm.zcc_free(ptr, len)
  }
}

function readReport(wasm: Wasm.Exports, handle: number) {
  const ptr = wasm.zcc_report(handle) >>> 0
  const len = wasm.zcc_report_len(handle) >>> 0
  if (len > 16 << 20) throw new Errors.HostError('report-limit', 'Report exceeds 16 MiB.')
  return decoder.decode(new Uint8Array(wasm.memory.buffer, ptr, len))
}

function recoverCalls(wasm: Wasm.Exports, options: { handle: number; pending: Map<number, Call> }) {
  const { handle, pending } = options
  if (wasm.zcc_waiting(handle) !== 0)
    throw new Errors.HostError('invalid-report', 'Cannot recover pending calls.')
  pending.clear()
  return Report.read(pending, { code: 0, json: readReport(wasm, handle) }).pending
}

function busy(): never {
  throw new Errors.HostError('busy', 'The runtime or session is busy.')
}

type Owner = {
  narrow(tools?: readonly string[]): void
  close(): void
  exclusive<T>(operation: () => T): T
  live(): number
  wasm: Wasm.Exports
}

function report(
  owner: Owner,
  options: { code: number; pending: Map<number, Call>; recover: boolean },
): State {
  const { code, pending, recover } = options
  if (code === -1) throw new Errors.HostError('session-unavailable', 'Restore a checkpoint.')
  const handle = owner.live()
  const json = code === 3 ? '' : readReport(owner.wasm, handle)
  const stop = Report.read(pending, { code, json })
  if (stop.status !== 'waiting') return stop

  // The first wait after a paused thaw can include calls from before the snapshot.
  const calls = recover ? recoverCalls(owner.wasm, { handle, pending }) : stop.pending
  if (calls.length) return { ...stop, pending: calls }
  owner.close()
  const error = { message: 'The cell waits without a pending call.' }
  return { error, events: stop.events, pending: [], status: 'failed' }
}

function open(
  owner: Owner,
  options: {
    finish?: () => void
    first: () => number
    restored?: 'waiting' | 'paused'
    shared?: Driver.Batch['shared'] | undefined
  },
): Cell {
  const { exclusive, wasm } = owner
  let handle = owner.live()
  const pending = new Map<number, Call>()
  let recover = options.restored === 'paused'

  function live() {
    if (!handle) throw new Errors.HostError('closed', 'Cell is closed.')
    return owner.live()
  }

  function close() {
    if (handle) owner.close()
    handle = 0
    pending.clear()
  }

  function step(operation: () => number): State {
    try {
      const code = operation()
      const limit = code === 2 ? wasm.zcc_limit(handle) : 0
      const failed = report(owner, { code, pending, recover })
      // The engine reports a fuel or heap stop as a failure with diagnostic text. Name the limit.
      const stop: State = limit
        ? {
            events: failed.events,
            limit: limit === 1 ? 'fuel' : 'memoryBytes',
            pending: [],
            status: 'limited',
          }
        : failed
      if (stop.status === 'waiting') {
        recover = false
        if (options.shared && !options.shared.tree) {
          options.shared.tree = wasm.zcc_share(handle)
          if (!options.shared.tree)
            throw new Errors.HostError('out-of-memory', 'Cannot share the cell budget.')
        }
      }
      // A terminal session turn no longer owns the handle, even before its caller closes it.
      if (options.finish && stop.status !== 'paused' && stop.status !== 'waiting') {
        handle = 0
        options.finish()
      }
      return stop
    } catch (error) {
      close()
      throw error
    }
  }

  let state = step(options.first)
  // A waiting thaw returns the full pending list and past writes, not new effects.
  if (options.restored === 'waiting') state = { ...state, events: [] }

  function settle(id: number, reply: { value: Json; failed: number; now?: number | undefined }) {
    live()
    if (state.status !== 'waiting' || !pending.has(id))
      throw new Errors.HostError('unknown-call', 'No such pending call.')
    const bytes = encoder.encode(serialize(reply.value))
    pending.delete(id)
    if (reply.now !== undefined) wasm.zcc_advance(handle, reply.now)
    const use = (ptr: number, len: number) => wasm.zcc_resolve(handle, id, ptr, len, reply.failed)
    state = step(() => argument(wasm, { bytes, use }))
    return state
  }

  return {
    close: () => exclusive(close),
    proceed: () =>
      exclusive(() => {
        live()
        if (state.status !== 'paused')
          throw new Errors.HostError('not-paused', 'Cell is not paused.')
        return (state = step(() => wasm.zcc_proceed(handle)))
      }),
    reject: (options) =>
      exclusive(() => settle(options.id, { failed: 1, now: options.now, value: options.message })),
    resolve: (options) =>
      exclusive(() => settle(options.id, { failed: 0, now: options.now, value: options.value })),
    snapshot: () => exclusive(() => snapshot(wasm, live())),
    get state() {
      return state
    },
  }
}

function validateInput(source: string, options: exec.Options, allowed: readonly string[]) {
  if (typeof source !== 'string') throw new TypeError('Expected cell source.')
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    'source' in options ||
    Object.keys(options).some((key) => !allowed.includes(key)) ||
    (options.language !== undefined && options.language !== 'js' && options.language !== 'ts') ||
    (options.signal !== undefined && !(options.signal instanceof AbortSignal)) ||
    (options.onEvent !== undefined && typeof options.onEvent !== 'function') ||
    (options.limits !== undefined &&
      (!options.limits ||
        typeof options.limits !== 'object' ||
        Array.isArray(options.limits) ||
        Object.keys(options.limits).some(
          (key) => !['slice', 'maxChecks', 'memoryBytes'].includes(key),
        )))
  )
    throw new Errors.HostError('invalid-policy', 'Invalid cell policy.')
}

// The engine's generator needs a nonzero 64-bit seed and a finite, non-negative start time.
function deterministic(input: spawn.Options['deterministic']) {
  if (input === undefined) return undefined
  const valid =
    input !== null &&
    typeof input === 'object' &&
    (typeof input.seed === 'bigint' || Number.isSafeInteger(input.seed)) &&
    typeof input.startedAt === 'number' &&
    Number.isFinite(input.startedAt) &&
    input.startedAt >= 0
  if (!valid) throw new Errors.HostError('invalid-limit', 'Invalid deterministic cell.')
  const seed = BigInt(input.seed)
  if (seed <= 0n || seed >= 1n << 64n)
    throw new Errors.HostError('invalid-limit', 'Invalid deterministic cell.')
  return { seed, startedAt: input.startedAt }
}

function syntax(wasm: Wasm.Exports, options: spawn.Options) {
  const start = options.language === 'ts' ? wasm.zcc_start_ts : wasm.zcc_start
  if (!start)
    throw new Errors.HostError('unsupported-language', 'TypeScript requires the TypeScript module.')
  return start
}

function resumed(phase: number) {
  return {
    first: () => (phase === 2 ? 3 : 0),
    restored: phase === 2 ? ('paused' as const) : ('waiting' as const),
  }
}

function turn(
  owner: Owner,
  options: {
    input: exec.Options
    source: string
    finish: () => void
    shared?: Driver.Batch['shared'] | undefined
  },
) {
  const { input, finish } = options
  const handle = owner.live()
  syntax(owner.wasm, input)
  const checks = BigInt(limit(input.limits?.maxChecks ?? maxChecks))
  const slice = BigInt(limit(input.limits?.slice ?? 0))
  const typed = Number(input.language === 'ts')
  return open(owner, {
    finish,
    shared: options.shared,
    first: () =>
      argument(owner.wasm, {
        bytes: encoder.encode(options.source),
        use: (ptr, len) => {
          if (!input.tools) return owner.wasm.zcc_turn(handle, ptr, len, typed, checks, slice, 0, 0)
          return argument(owner.wasm, {
            bytes: encoder.encode(JSON.stringify(input.tools)),
            use: (at, size) =>
              owner.wasm.zcc_turn(handle, ptr, len, typed, checks, slice, at, size),
          })
        },
      }),
  })
}

function observe(handle: Owner, signal: AbortSignal) {
  type Entry = {
    listener: (event: CellEvent) => void
    name: CellEvent['type'] | 'event'
  }
  const listeners = new Map<number, Entry>()
  let nextId = 0
  const clear = () => listeners.clear()

  function find(name: Entry['name'], listener: unknown) {
    for (const [id, entry] of listeners)
      if (entry.name === name && entry.listener === listener) return id
    return undefined
  }

  const addEventListener: Session['addEventListener'] = (name, listener) => {
    handle.live()
    const id = find(name, listener) ?? nextId++
    if (!listeners.has(id)) {
      if (!listeners.size) signal.addEventListener('abort', clear, { once: true })
      // The dispatch check below narrows the event to the registered type.
      listeners.set(id, { listener: listener as Entry['listener'], name })
    }
    return () => remove(id)
  }

  function remove(id: number) {
    listeners.delete(id)
    if (!listeners.size) signal.removeEventListener('abort', clear)
  }

  const removeEventListener: Session['removeEventListener'] = (name, listener) => {
    const id = find(name, listener)
    if (id !== undefined) remove(id)
  }

  return {
    addEventListener,
    emit(event: CellEvent) {
      // Map iteration skips removals but also visits additions without this boundary.
      const end = nextId
      for (const [id, { listener, name }] of listeners) {
        if (id >= end) break
        if (name === 'event' || name === event.type) listener(event)
      }
    },
    // Cancelling a waiting turn closes the handle without calling session.close().
    owner: {
      ...handle,
      close() {
        signal.removeEventListener('abort', clear)
        clear()
        handle.close()
      },
    },
    removeEventListener,
  }
}

function session(handle: Owner, options: { defaults: Policy.Defaults; phase?: number }): Session {
  const { defaults, phase } = options
  const { addEventListener, emit, owner, removeEventListener } = observe(handle, defaults.signal)
  const { exclusive, wasm } = owner
  let current: Cell | undefined
  let driving = false
  function finish() {
    current = undefined
  }
  if (phase === 2 || phase === 3) current = open(owner, { ...resumed(phase), finish })

  function manual() {
    if (driving) busy()
    return owner.live()
  }

  function prepare(source: string, input: exec.Options, automatic: boolean) {
    manual()
    if (current) busy()
    validateInput(
      source,
      input,
      automatic ? ['language', 'limits', 'tools', 'signal', 'onEvent'] : ['language', 'limits'],
    )
    const turn = { ...input, limits: { ...input.limits } }
    if ('memoryBytes' in turn.limits)
      throw new Errors.HostError('invalid-policy', 'Session policy fixes memory.')
    return Policy.resolve(defaults, turn)
  }

  function spawn(source: string, input: spawn.Options, shared?: Driver.Batch['shared']) {
    const cell = turn(owner, { finish, input, source, shared })
    if (cell.state.status === 'paused' || cell.state.status === 'waiting') current = cell
    return cell
  }

  return {
    addEventListener,
    close: () =>
      exclusive(() => {
        if (driving) busy()
        owner.close()
        finish()
      }),
    get current() {
      manual()
      return current
    },
    async exec(source, input = {}) {
      const turn = exclusive(() => {
        const options = prepare(source, input, true)
        return { ...options, ...Policy.routes(defaults, options) }
      })
      turn.signal = turn.signal ? AbortSignal.any([defaults.signal, turn.signal]) : defaults.signal
      const notify = turn.onEvent
      turn.onEvent = (event) => {
        emit(event)
        notify?.(event)
      }
      driving = true
      owner.narrow(turn.tools)
      try {
        return await Driver.run((slice) => {
          const input = { ...turn, limits: { ...turn.limits, slice } }
          return exclusive(() => spawn(source, input, turn.shared))
        }, turn)
      } finally {
        owner.narrow()
        driving = false
      }
    },
    off: removeEventListener,
    on: addEventListener,
    removeEventListener,
    snapshot: () => exclusive(() => snapshot(wasm, manual())),
    spawn: (source, input = {}) => exclusive(() => spawn(source, prepare(source, input, false))),
  }
}

async function reactor(defaults: Policy.Defaults) {
  const policies = new Map<number, Policy.Bound>()
  const wasm = await Wasm.load(defaults, policies)
  let entered = false
  // A synchronous provider can close its owner from a wasm import. Free only after return.
  function release() {
    if (entered) return
    for (const handle of policies.keys()) wasm.zcc_close(handle)
    policies.clear()
  }
  defaults.signal.addEventListener('abort', release, { once: true })
  function exclusive<T>(operation: () => T): T {
    if (entered) busy()
    entered = true
    try {
      return operation()
    } finally {
      entered = false
      if (defaults.signal.aborted) release()
    }
  }

  function bind(handle: number, base?: Policy.Bound): Owner {
    if (!handle) throw new Errors.HostError('out-of-memory', 'Cannot open the cell.')
    // Crypto bytes reach Node and Web images through the bridge. The engine reads the rest.
    const sandbox = base && defaults.random ? { ...base, random: defaults.random } : base
    if (sandbox) {
      policies.set(handle >>> 0, sandbox)
      wasm.zcc_bind?.(handle)
    }
    if (defaults.clock || defaults.random) wasm.zcc_journal?.(handle, 1)
    return {
      narrow(tools) {
        if (!sandbox || !policies.has(handle >>> 0)) return
        if (!tools) return void policies.set(handle >>> 0, sandbox)
        const kept = Object.entries(sandbox.tools ?? {}).filter(([name]) => tools.includes(name))
        policies.set(handle >>> 0, {
          ...sandbox,
          ...(!tools.includes('fs') && { fs: { provider: () => null } }),
          tools: Object.fromEntries(kept),
        })
      },
      close() {
        if (!handle) return
        if (!sandbox || policies.delete(handle >>> 0)) wasm.zcc_close(handle)
        handle = 0
      },
      exclusive,
      live() {
        if (!handle || (sandbox && defaults.signal.aborted))
          throw new Errors.HostError('closed', 'Cell is closed.')
        return handle
      },
      wasm,
    }
  }

  return { bind, defaults, exclusive, wasm }
}

type Reactor = Awaited<ReturnType<typeof reactor>>

// The current owner supplies private roots on both open and restore. Never revive a provider.
// Every cell gets a policy, even an empty one, so owner disposal closes it.
function workspace(host: Reactor): Policy.Bound {
  const lib = host.wasm.zcc_lib?.() ?? 0
  if (lib === 0) return {}
  const { fs, cwd, env, tools } = host.defaults.bindings()
  if (lib !== 2) return { tools }
  return { fs, cwd, env, tools }
}

function restore(
  host: Reactor,
  options: Parameters<Cells['restore']>[0] & { persistent: boolean },
) {
  const { bind, defaults, wasm } = host
  const { persistent } = options
  const bytes = options.snapshot
  // Raw portable snapshots never grant access to this runtime's host providers.
  const { limits = {} } = Policy.resolve(defaults, { limits: options.limits ?? {} })
  // The cell snapshot starts with the slice and then cellrun.Phase, not Cell.State.
  // Bit 0x40 marks a deterministic cell, which the engine restores on its own.
  const phase = ((bytes[8] ?? 0) & 0xbf) - (persistent ? 128 : 0)
  if (phase !== 2 && phase !== 3 && !(persistent && phase === 4))
    throw new Errors.HostError('invalid-snapshot', 'Invalid cell snapshot.')
  const handle = argument(wasm, {
    bytes,
    use: (ptr, len) => {
      // Restrict the scheduler header on the private copy, never the caller's checkpoint.
      const slice = BigInt(limit(limits.slice ?? 0))
      if (slice) {
        const header = new DataView(wasm.memory.buffer, ptr, len)
        const saved = header.getBigUint64(0, true)
        if (!saved || saved > slice) header.setBigUint64(0, slice, true)
      }
      const thaw = persistent ? wasm.zcc_session_thaw : wasm.zcc_thaw
      return thaw(
        limit(limits.memoryBytes ?? memoryBytes, 0xffffffff),
        BigInt(limit(limits.maxChecks ?? 0)),
        ptr,
        len,
      )
    },
  })
  if (!handle) throw new Errors.HostError('invalid-snapshot', 'Cannot restore the snapshot.')
  return {
    owner: bind(handle, workspace(host)),
    phase,
    defaults: { ...defaults, limits },
  }
}

function allocate(host: Reactor, options: spawn.Options) {
  const { bind, defaults, wasm } = host
  const { limits = {}, storageBytes = 1 << 20, stored = {} } = options
  const context = JSON.stringify({
    grants: defaults.bindings().names,
    sync: Object.keys(defaults.bindings().tools),
    all_tools: options.allTools,
    ...inputs(options),
    ordered: true,
    room: limit(storageBytes, 0xffffffff),
    stored: Object.entries(stored).map((entry) => ({
      key: entry[0],
      value: serialize(entry[1]),
    })),
  })
  const handle = wasm.zcc_open_sliced(
    limit(limits.memoryBytes ?? memoryBytes, 0xffffffff),
    BigInt(limit(limits.maxChecks ?? maxChecks)),
    BigInt(limit(limits.slice ?? 0)),
  )
  return {
    context,
    owner: bind(handle, workspace(host)),
    defaults: { ...defaults, limits },
  }
}

function start(
  owner: Owner,
  options: {
    context: string
    source: string
    run: Wasm.Exports['zcc_start']
    shared?: Driver.Batch['shared']
  },
) {
  const { wasm } = owner
  return open(owner, {
    shared: options.shared,
    first: () =>
      argument(wasm, {
        bytes: encoder.encode(options.context),
        use: (ptr, len) =>
          argument(wasm, {
            bytes: encoder.encode(options.source),
            use: (src, size) => options.run(owner.live(), ptr, len, src, size),
          }),
      }),
  })
}

// A fresh, metered run never inherits the owner's session providers, only its clock and random.
function isolated(host: Reactor) {
  const { bind, exclusive, wasm } = host
  return (options: {
    bindings: ReturnType<Policy.Defaults['bindings']>
    fuel: number
    inputs: ReturnType<typeof inputs>
    memoryBytes: number
    parent: number
    shared: Driver.Batch['shared']
    source: string
  }) =>
    exclusive(() => {
      const { memoryBytes, parent, shared } = options
      const fuel = BigInt(options.fuel)
      const handle = parent
        ? wasm.zcc_child(parent, memoryBytes, fuel)
        : wasm.zcc_isolated(memoryBytes, fuel)
      // A child that cannot borrow its budget stops the run as a limit, never a host failure.
      if (!handle || handle === -1) return handle === -1 ? 'fuel' : 'memoryBytes'
      const { names, fs, cwd, env, tools } = options.bindings
      const lib = wasm.zcc_lib?.() ?? 0
      const policy = lib === 2 ? { cwd, env, fs, tools } : lib === 1 ? { tools } : undefined
      return start(bind(handle, policy), {
        context: JSON.stringify({
          ...options.inputs,
          grants: names,
          sync: Object.keys(tools),
          ordered: true,
          room: 0,
          stored: [],
        }),
        run: host.defaults.typescript ? wasm.zcc_start_ts! : wasm.zcc_start,
        shared,
        source: options.source,
      })
    })
}

/** Bind the reactor to the cell methods. No view survives a wasm allocation. */
export async function create(defaults: Policy.Defaults): Promise<
  Cells & {
    isolated: ReturnType<typeof isolated>
    tree(limits: { memoryBytes: number; fuel: number }): { tree: number; release(): void }
  }
> {
  const host = await reactor(defaults)
  const { exclusive, wasm } = host
  return {
    isolated: isolated(host),
    tree(limits) {
      const tree = exclusive(() => wasm.zcc_tree(limits.memoryBytes, BigInt(limits.fuel)))
      if (!tree) throw new Errors.HostError('out-of-memory', 'Cannot allocate a shared budget.')
      return { tree, release: () => exclusive(() => wasm.zcc_release(tree)) }
    },
    restore: (input) =>
      exclusive(() => {
        const { owner, phase } = restore(host, { ...input, persistent: false })
        return open(owner, resumed(phase))
      }),
    session: {
      create: (input = {}) =>
        exclusive(() => {
          const setup = allocate(host, Policy.resolve(defaults, input))
          const { owner, context } = setup
          try {
            const code = argument(wasm, {
              bytes: encoder.encode(context),
              use: (ptr, len) => wasm.zcc_session_init(owner.live(), ptr, len),
            })
            if (code !== 1)
              throw new Errors.HostError('session-unavailable', 'Cannot initialize the session.')
            return session(owner, setup)
          } catch (error) {
            owner.close()
            throw error
          }
        }),
      restore: (input) =>
        exclusive(() => {
          const setup = restore(host, { ...input, persistent: true })
          return session(setup.owner, setup)
        }),
    },
    spawn: (source, input = {}) =>
      exclusive(() => {
        validateInput(source, input, [
          'allTools',
          'bytes',
          'context',
          'deterministic',
          'language',
          'limits',
          'storageBytes',
          'stored',
        ])
        const options = Policy.resolve(defaults, input)
        const run = syntax(wasm, options)
        const seeded = deterministic(options.deterministic)
        const { context, owner } = allocate(host, options)
        if (seeded && wasm.zcc_deterministic(owner.live(), seeded.seed, seeded.startedAt) !== 0) {
          owner.close()
          throw new Errors.HostError('invalid-limit', 'Invalid deterministic cell.')
        }
        return start(owner, { context, run, source })
      }),
  }
}
