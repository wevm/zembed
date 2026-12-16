/**
 * Owns wasm handles, temporary arguments and the last stop of each live cell.
 * @module
 */
import * as Errors from '../Errors.js'
import type {
  Answer,
  Call,
  Cell,
  CellEvent,
  Cells,
  exec,
  Json,
  Log,
  Output,
  Result,
  Session,
  spawn,
  State,
} from '../Cell.js'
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
  return Report.read(pending, { code: 0, json: readReport(wasm, handle) })
}

// Every SDK caps a run's output at 16 MiB of UTF-8, at least one byte per chunk.
const maxOutput = 16 << 20

type Ending = Result extends infer R
  ? R extends unknown
    ? Omit<R, 'logs' | 'output' | 'stored' | 'value'>
    : never
  : never

// Map a terminal cell state to the status a result reports.
function ending(state: State): Ending {
  if (state.status === 'failed') return { error: state.error, status: 'failed' }
  if (state.status === 'limited') return { limit: state.limit, status: 'limited' }
  return { status: 'ok' }
}

function busy(): never {
  throw new Errors.HostError('busy', 'The runtime or session is busy.')
}

type Owner = {
  narrow(tools?: readonly string[]): void
  close(): void
  exclusive<T>(operation: () => T): T
  /** Route the cell's synchronous tool requests and clock reads through `hook`. */
  hook(hook: Wasm.Hook): void
  live(): number
  wasm: Wasm.Exports
}

function report(
  owner: Owner,
  options: {
    code: number
    pending: Map<number, Call>
    recover: boolean
    /** A host that owns time, or a restored cell's host, decides how long an idle cell waits. */
    idle: boolean
    /** A restored cell reports its earlier writes. A session turn reports only its own. */
    restored: boolean
  },
): State {
  const { code, pending, recover } = options
  if (code === -1) throw new Errors.HostError('session-unavailable', 'Restore a checkpoint.')
  const handle = owner.live()
  const json = code === 3 ? '' : readReport(owner.wasm, handle)
  const stop = Report.read(pending, { code, json })
  if (stop.status !== 'waiting') return stop

  // The first wait after a paused thaw can include calls and writes from before the snapshot.
  const waiting = recover ? recoverCalls(owner.wasm, { handle, pending }) : undefined
  const calls = waiting ? waiting.pending : stop.pending
  const events = waiting && options.restored ? recovered(waiting.events, stop.events) : stop.events
  if (calls.length || options.idle) return { ...stop, events, pending: calls }
  owner.close()
  const error = { message: 'The cell waits without a pending call.' }
  return { error, events: stop.events, pending: [], status: 'failed' }
}

// Put a restored cell's earlier writes ahead of the report. A key the report writes again keeps
// only the report's later events.
function recovered(waiting: readonly CellEvent[], events: readonly CellEvent[]): CellEvent[] {
  const written = new Set(events.flatMap((event) => (event.type === 'store' ? [event.key] : [])))
  const stores = waiting.filter((event) => event.type === 'store' && !written.has(event.key))
  return [...stores, ...events]
}

function open(
  owner: Owner,
  options: {
    answers?: readonly Answer[] | undefined
    finish?: () => void
    first: () => number
    restored?: 'waiting' | 'paused'
    routes?: (() => Driver.Batch) | undefined
    record?: boolean | undefined
    shared?: Driver.Batch['shared'] | undefined
    timers?: spawn.Options['timers']
  },
): Cell {
  const { exclusive, wasm } = owner
  let handle = owner.live()
  const pending = new Map<number, Call>()
  // Only a deterministic cell records, since only its run repeats from the same answers.
  const answers: Answer[] = []
  // A replay moves one cursor through the answers. Settles, sync tool calls and clock reads
  // share it. `reading` and `used` locate the next replayed read in the clock run at the cursor.
  const tape = { cursor: 0, diverged: false, list: options.answers ?? [], reading: 0, used: 0 }
  // The open clock run, the last answer, until another answer or a take.
  let run: [number, number][] | undefined
  if (options.record) {
    owner.hook({ clock, tool: sync })
    wasm.zcc_clock(handle, 1)
  }
  let recover = options.restored === 'paused'
  // A session turn owns `finish`. Only a restored cell keeps waiting and recovers its writes.
  const restored = options.restored !== undefined && !options.finish
  const idle = restored || options.timers === 'manual'
  // The loop owns supplied calls while it waits on them, so a snapshot never sees them.
  let work: ReturnType<typeof Driver.queue> | undefined
  let iterating = false
  let result: Result | undefined
  let settled = 0

  function live() {
    if (!handle) throw new Errors.HostError('closed', 'Cell is closed.')
    return owner.live()
  }

  function close() {
    work?.close()
    work = undefined
    if (handle) owner.close()
    handle = 0
    pending.clear()
  }

  function step(operation: () => number): State {
    try {
      const code = operation()
      const limit = code === 2 ? wasm.zcc_limit(handle) : 0
      const failed = report(owner, { code, idle, pending, recover, restored })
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
  // A waiting thaw returns the full pending list. A restored cell reports its past writes.
  if (options.restored === 'waiting')
    state = { ...state, events: restored ? state.events.filter((e) => e.type === 'store') : [] }

  function settle(id: number, reply: { value: Json; failed: number; now?: number | undefined }) {
    live()
    if (state.status !== 'waiting' || !pending.has(id))
      throw new Errors.HostError('unknown-call', 'No such pending call.')
    const bytes = encoder.encode(serialize(reply.value))
    const call = pending.get(id)
    if (options.record && call) keep(answer(call, reply))
    pending.delete(id)
    settled++
    if (reply.now !== undefined) wasm.zcc_advance(handle, reply.now)
    const use = (ptr: number, len: number) => wasm.zcc_resolve(handle, id, ptr, len, reply.failed)
    state = step(() => argument(wasm, { bytes, use }))
    return state
  }

  if (options.answers) {
    try {
      replay(options.answers)
    } catch (error) {
      close()
      throw error
    }
    // As after a thaw, the stop reports the pending list and the values the cell holds, not the
    // replayed effects. A store after the last answer is among the held values.
    const held =
      state.status === 'waiting' ? recoverCalls(wasm, { handle, pending: new Map() }) : undefined
    state = { ...state, events: held ? held.events.filter((e) => e.type === 'store') : [] }
  }

  // Each answer must settle the call the run makes at that point, or the run diverged. Sync
  // answers leave the tape during the steps, since the guest's synchronous calls read them.
  function replay(list: readonly Answer[]) {
    diverged()
    while (tape.cursor < list.length) {
      // A slice can read the clock or call a sync tool, which moves the cursor.
      if (state.status === 'paused') {
        state = step(() => wasm.zcc_proceed(handle))
        diverged()
        continue
      }
      const index = tape.cursor
      const recorded = list[index]!
      if (isClock(recorded))
        throw new Errors.HostError('diverged', `Answer ${index} holds clock reads the run skipped.`)
      const id = recorded.call.id
      const call = state.status === 'waiting' && !recorded.sync ? pending.get(id) : undefined
      if (!call)
        throw new Errors.HostError('diverged', `Answer ${index} finds no pending call ${id}.`)
      if (!same(call, recorded.call))
        throw new Errors.HostError('diverged', `Answer ${index} differs from call ${id}.`)
      tape.cursor++
      settle(
        id,
        'message' in recorded
          ? { failed: 1, now: recorded.now, value: recorded.message }
          : { failed: 0, now: recorded.now, value: recorded.value },
      )
      diverged()
    }
  }

  function diverged() {
    if (tape.diverged)
      throw new Errors.HostError(
        'diverged',
        'A sync tool call or clock read differs from its answer.',
      )
  }

  // Another answer closes the open clock run.
  function keep(recorded: Answer) {
    run = undefined
    answers.push(recorded)
  }

  // Reads in a row that return one millisecond share a reading, so a busy loop adds at most one
  // reading per millisecond it runs.
  function clock(read: () => number): number {
    const ms = (tape.cursor < tape.list.length ? replayed() : undefined) ?? whole(read())
    const last = run?.at(-1)
    if (last && last[0] === ms && last[1] < 0xffffffff) last[1]++
    else if (run) run.push([ms, 1])
    else {
      run = [[ms, 1]]
      answers.push({ call: { type: 'clock' }, value: run })
    }
    return ms
  }

  // A read where the answers hold another kind of answer, or a reading past the clock run,
  // diverged. It reads the host's clock instead, so a busy loop still ends before spawn throws.
  function replayed(): number | undefined {
    if (tape.diverged) return undefined
    const recorded = tape.list[tape.cursor]
    const readings = recorded && isClock(recorded) ? recorded.value : undefined
    const reading = Array.isArray(readings) ? readings[tape.reading] : undefined
    if (!readings || !valid(reading)) {
      tape.diverged = true
      return undefined
    }
    tape.used++
    if (tape.used === reading[1]) {
      tape.used = 0
      tape.reading++
    }
    if (tape.reading === readings.length) {
      tape.reading = 0
      tape.cursor++
    }
    return reading[0]
  }

  // A replay returns the recorded reply without running the tool. Past the tape, the tool runs.
  function sync(input: unknown, run: () => Json): Json {
    if (!Array.isArray(input) || input.length !== 3) return run()
    const [name, action, given] = input as [unknown, unknown, Json]
    if (typeof name !== 'string' || typeof action !== 'string') return run()
    const call: Call = { id: 0, input: given, name: `${name}.${action}`, type: 'tool' }
    const recorded = tape.list[tape.cursor]
    if (recorded && (!recorded.sync || !same(call, recorded.call))) {
      tape.diverged = true
      return { failed: true }
    }
    if (recorded) tape.cursor++
    const reply = recorded ? ('message' in recorded ? null : { value: recorded.value }) : run()
    // The bridge's reply is `{ value }` or `{ failed: true }`, and the guest throws on failure.
    const value = reply && typeof reply === 'object' && 'value' in reply ? reply.value : undefined
    keep({
      call,
      ...(value === undefined ? { message: 'Tool failed' } : { value }),
      sync: true,
    })
    return value === undefined ? { failed: true } : { value }
  }

  // Supplied calls and timers run only here. Each yield leaves nothing of Zembed's in flight,
  // so a snapshot taken in the loop body never captures half-done work.
  async function* loop(): AsyncGenerator<State, Result, undefined> {
    if (iterating) busy()
    iterating = true
    // The loop never lends this cell's budget, since a lending cell cannot snapshot. A nested
    // run takes its own budget from the sandbox's limits, as a direct host call does.
    const batch = options.routes?.()
    const dispatched = new Set<number>()
    const events: CellEvent[] = []
    const logs: Log[] = []
    const output: Output[] = []
    const stored: Record<string, Json> = {}
    let charged = 0
    let seen: State | undefined
    let yielded = -1
    let done = false
    try {
      for (;;) {
        live()
        if (state !== seen) {
          seen = state
          for (const event of state.events) {
            events.push(event)
            if (event.type === 'store') stored[event.key] = event.value
            // A manual cell's messages reach its host and charge nothing, as in Zig's loop.
            if (event.type === 'message') continue
            charged += Driver.charge(event)
            if (charged > maxOutput) return stop({ limit: 'outputBytes', status: 'limited' })
            if (event.type === 'text' || event.type === 'image' || event.type === 'audio')
              output.push(event)
            if (event.type === 'log') logs.push({ level: event.level, text: event.text })
          }
        }
        if (state.status === 'paused') {
          exclusive(() => (state = step(() => wasm.zcc_proceed(handle))))
          continue
        }
        if (state.status !== 'waiting') break
        if (batch) work ??= Driver.queue({ routes: batch.routes })
        // A timer the guest cleared leaves `pending`, so cancel its callback.
        for (const id of work?.timers ?? [])
          if (!state.pending.some((call) => call.id === id)) work?.clear(id)
        for (const call of state.pending) {
          if (!work || !batch || dispatched.has(call.id)) continue
          if (call.type === 'timer') {
            if (options.timers === 'manual') continue
            dispatched.add(call.id)
            work.schedule(call)
            continue
          }
          // Admission registers file actions on first use, so it runs before the lookup.
          if (!call.name.startsWith('fs.') && !Object.hasOwn(batch.routes, call.name)) continue
          const refusal = batch.admit(call)
          if (refusal === 'operations') return stop({ limit: 'operations', status: 'limited' })
          if (refusal === 'denied') return stop({ status: 'denied', tool: call.name })
          if (refusal === 'invalid')
            return stop({ error: { message: `Invalid ${call.name} request.` }, status: 'failed' })
          if (!Object.hasOwn(batch.routes, call.name)) continue
          dispatched.add(call.id)
          work.start(call)
        }
        const reply = work?.take(state.pending)
        if (reply) {
          exclusive(() =>
            settle(
              reply.id,
              'message' in reply
                ? { failed: 1, value: reply.message }
                : { failed: 0, value: reply.value },
            ),
          )
          continue
        }
        if (state.pending.some((call) => dispatched.has(call.id))) {
          await work?.wait()
          continue
        }
        // Only the host's calls remain. The loop body answers at least one before the next pass.
        if (yielded === settled)
          throw new Errors.HostError('unanswered', 'Answer a pending call before the next pass.')
        yielded = settled
        const view: State = { ...state, events: events.splice(0) }
        yield view
      }
      done = true
    } finally {
      iterating = false
      work?.close()
      work = undefined
      if (!done && !result) close()
    }
    // A finished run's value shares the output budget, as the report's other payloads do.
    const value = state.status === 'ok' ? state.value : undefined
    if (value !== undefined && charged + Driver.chargeValue(value) > maxOutput) {
      result = { status: 'limited', limit: 'outputBytes', output, logs, stored }
      return result
    }
    result = { ...ending(state), output, logs, stored, ...(value !== undefined && { value }) }
    return result

    function stop(end: Ending) {
      done = true
      close()
      result = { ...end, output, logs, stored }
      return result
    }
  }

  return {
    [Symbol.asyncIterator]: loop,
    close: () => exclusive(close),
    get result() {
      return result
    },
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
    snapshot: () =>
      exclusive(() => {
        if (work?.active || work?.timers.size)
          throw new Errors.HostError('busy', 'Supplied calls are still running.')
        return snapshot(wasm, live())
      }),
    get state() {
      return state
    },
    takeAnswers: () => {
      // The next read opens a new clock run, since the taken one belongs to the caller.
      run = undefined
      return answers.splice(0)
    },
  }
}

// An answer records the call it settled, so a replay can check the run made the same call.
function answer(call: Call, reply: { value: Json; failed: number; now?: number | undefined }) {
  const now = reply.now === undefined ? {} : { now: reply.now }
  if (reply.failed) return { call, message: String(reply.value), ...now }
  return { call, value: reply.value, ...now }
}

function isClock(answer: Answer): answer is Extract<Answer, { call: { type: 'clock' } }> {
  return answer.call.type === 'clock'
}

// Whole milliseconds, so the reads within one millisecond share a reading.
function whole(time: number) {
  const ms = Math.floor(time)
  return Number.isFinite(ms) && ms >= 0 ? ms : 0
}

// A stored reading is `[milliseconds, count]`, with a count from 1 to 2^32 - 1.
function valid(reading: unknown): reading is [number, number] {
  return (
    Array.isArray(reading) &&
    reading.length === 2 &&
    typeof reading[0] === 'number' &&
    Number.isFinite(reading[0]) &&
    reading[0] >= 0 &&
    Number.isSafeInteger(reading[1]) &&
    reading[1] >= 1 &&
    reading[1] <= 0xffffffff
  )
}

function same(call: Call, recorded: Answer['call']) {
  if (call.type === 'timer') return recorded.type === 'timer' && call.delayMs === recorded.delayMs
  return (
    recorded.type === 'tool' &&
    call.name === recorded.name &&
    call.omitted === recorded.omitted &&
    serialize(call.input) === serialize(recorded.input)
  )
}

function validateInput(source: string, options: exec.Options, allowed: readonly string[]) {
  if (typeof source !== 'string') throw new TypeError('Expected cell source.')
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    'source' in options ||
    Object.keys(options).some((key) => !allowed.includes(key)) ||
    (options.typescript !== undefined && typeof options.typescript !== 'boolean') ||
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
  const start = options.typescript ? wasm.zcc_start_ts : wasm.zcc_start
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
    routes?: (() => Driver.Batch) | undefined
    shared?: Driver.Batch['shared'] | undefined
  },
) {
  const { input, finish } = options
  const handle = owner.live()
  syntax(owner.wasm, input)
  const checks = BigInt(limit(input.limits?.maxChecks ?? maxChecks))
  const slice = BigInt(limit(input.limits?.slice ?? 0))
  const typed = Number(input.typescript === true)
  return open(owner, {
    finish,
    routes: options.routes,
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
  if (phase === 2 || phase === 3)
    current = open(owner, { ...resumed(phase), finish, routes: () => Policy.routes(defaults, {}) })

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
      automatic ? ['limits', 'onEvent', 'signal', 'tools', 'typescript'] : ['limits', 'typescript'],
    )
    const turn = { ...input, limits: { ...input.limits } }
    if ('memoryBytes' in turn.limits)
      throw new Errors.HostError('invalid-policy', 'Session policy fixes memory.')
    return Policy.resolve(defaults, turn)
  }

  function spawn(source: string, input: spawn.Options, shared?: Driver.Batch['shared']) {
    // A manual turn's loop runs the session's supplied tools. An automatic turn drives itself.
    const routes = shared ? undefined : () => Policy.routes(defaults, input)
    const cell = turn(owner, { finish, input, routes, source, shared })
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
  // A policy entry changes with each session turn's tools, so hooks keep their own map.
  const hooks = new Map<number, Wasm.Hook>()
  const wasm = await Wasm.load(defaults, { hooks, policies })
  let entered = false
  // A synchronous provider can close its owner from a wasm import. Free only after return.
  function release() {
    if (entered) return
    for (const handle of policies.keys()) wasm.zcc_close(handle)
    policies.clear()
    hooks.clear()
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
        hooks.delete(handle >>> 0)
        if (!sandbox || policies.delete(handle >>> 0)) wasm.zcc_close(handle)
        handle = 0
      },
      exclusive,
      hook(hook) {
        if (handle) hooks.set(handle >>> 0, hook)
      },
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
  // The module returns 1, never a cell's address, for a snapshot from another build or image.
  if (handle === 1)
    throw new Errors.HostError('stale-snapshot', 'Another build or image wrote the snapshot.')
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
    answers?: readonly Answer[] | undefined
    record?: boolean | undefined
    routes?: (() => Driver.Batch) | undefined
    shared?: Driver.Batch['shared']
    timers?: spawn.Options['timers']
  },
) {
  const { wasm } = owner
  return open(owner, {
    answers: options.answers,
    record: options.record,
    routes: options.routes,
    shared: options.shared,
    timers: options.timers,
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
        const setup = restore(host, { ...input, persistent: false })
        const routes = () => Policy.routes(setup.defaults, {})
        const record = ((input.snapshot[8] ?? 0) & 0x40) !== 0
        return open(setup.owner, { ...resumed(setup.phase), record, routes })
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
          'answers',
          'bytes',
          'context',
          'deterministic',
          'limits',
          'storageBytes',
          'stored',
          'timers',
          'typescript',
        ])
        if (input.timers !== undefined && input.timers !== 'auto' && input.timers !== 'manual')
          throw new Errors.HostError('invalid-policy', 'Invalid cell policy.')
        if (input.answers !== undefined && !Array.isArray(input.answers))
          throw new Errors.HostError('invalid-policy', 'Invalid cell policy.')
        if (input.answers && !input.deterministic)
          throw new Errors.HostError('invalid-limit', 'Answers need a deterministic cell.')
        const options = Policy.resolve(defaults, input)
        const run = syntax(wasm, options)
        const seeded = deterministic(options.deterministic)
        const { context, owner } = allocate(host, options)
        if (seeded && wasm.zcc_deterministic(owner.live(), seeded.seed, seeded.startedAt) !== 0) {
          owner.close()
          throw new Errors.HostError('invalid-limit', 'Invalid deterministic cell.')
        }
        const routes = () => Policy.routes(defaults, options)
        return start(owner, {
          answers: input.answers,
          context,
          record: seeded !== undefined,
          routes,
          run,
          source,
          timers: options.timers,
        })
      }),
  }
}
