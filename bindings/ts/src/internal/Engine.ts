/**
 * Owns wasm handles, temporary arguments and the last stop of each live cell.
 * @module
 */
import * as Errors from '../Errors.js'
import type { Call, Cell, create as runtime, Json, Runtime, Sandbox, State } from '../Runtime.js'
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

function open(
  wasm: Wasm.Exports,
  options: {
    handle: number
    first: () => number
    restored?: 'waiting' | 'paused'
    policies: Map<number, Sandbox>
    sandbox: Sandbox
  },
): Cell {
  let handle = options.handle
  if (!handle) throw new Errors.HostError('out-of-memory', 'Cannot open the cell.')
  if (wasm.zcc_bind) {
    options.policies.set(handle >>> 0, options.sandbox)
    wasm.zcc_bind(handle)
  }
  const pending = new Map<number, Call>()
  let recover = options.restored === 'paused'

  function live() {
    if (!handle) throw new Errors.HostError('closed', 'Cell is closed.')
    return handle
  }

  function close() {
    options.policies.delete(handle >>> 0)
    if (handle) wasm.zcc_close(handle)
    handle = 0
    pending.clear()
  }

  function step(operation: () => number): State {
    try {
      const code = operation()
      const json = code === 3 ? '' : readReport(wasm, handle)
      const stop = Report.read(pending, { code, json })
      if (stop.status !== 'waiting') return stop
      // The first wait after a paused thaw can include calls from before the snapshot.
      const calls = recover ? recoverCalls(wasm, { handle, pending }) : stop.pending
      recover = false
      if (calls.length) return { ...stop, pending: calls }
      const error = { message: 'The cell waits without a pending call.' }
      return { error, events: stop.events, pending: [], status: 'failed' }
    } catch (error) {
      close()
      throw error
    }
  }

  let state = step(options.first)
  // A waiting thaw returns the full pending list and past writes, not new effects.
  if (options.restored === 'waiting') state = { ...state, events: [] }

  function settle(id: number, reply: { value: Json; failed: number }) {
    const bytes = encoder.encode(serialize(reply.value))
    live()
    if (state.status !== 'waiting' || !pending.has(id))
      throw new Errors.HostError('unknown-call', 'No such pending call.')
    pending.delete(id)
    const use = (ptr: number, len: number) => wasm.zcc_resolve(handle, id, ptr, len, reply.failed)
    state = step(() => argument(wasm, { bytes, use }))
    return state
  }

  return {
    close,
    proceed() {
      live()
      if (state.status !== 'paused') throw new Errors.HostError('not-paused', 'Cell is not paused.')
      return (state = step(() => wasm.zcc_proceed(handle)))
    },
    reject: (options) => settle(options.id, { failed: 1, value: options.message }),
    resolve: (options) => settle(options.id, { failed: 0, value: options.value }),
    snapshot: () => snapshot(wasm, live()),
    get state() {
      return state
    },
  }
}

/** Bind the reactor to the cell methods. No view survives a wasm allocation. */
export async function create(
  options: runtime.Options,
): Promise<Pick<Runtime, 'start' | 'restore'>> {
  const policies = new Map<number, Sandbox>()
  const wasm = await Wasm.load(options, policies)
  const defaults = options
  function validate(sandbox: Sandbox) {
    const lib = wasm.zcc_lib?.() ?? 0
    if ((lib < 2 && (sandbox.env || sandbox.fs)) || (lib === 0 && Object.keys(sandbox).length))
      throw new Errors.HostError('invalid-policy', 'Sandbox requires a compatible library.')
  }
  validate(options.sandbox ?? {})
  return {
    restore(options) {
      const bytes = options.snapshot
      // Raw portable snapshots never grant access to this runtime's host providers.
      const { sandbox = {}, limits = {} } = Policy.resolve(defaults, {
        sandbox: options.sandbox ?? {},
        limits: options.limits ?? {},
        source: '',
      })
      validate(sandbox)
      // The cell snapshot starts with the slice and then cellrun.Phase, not Cell.State.
      const phase = bytes[8]
      if (phase !== 2 && phase !== 3)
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
          return wasm.zcc_thaw(
            limit(limits.memoryBytes ?? memoryBytes, 0xffffffff),
            BigInt(limit(limits.maxChecks ?? 0)),
            ptr,
            len,
          )
        },
      })
      if (!handle) throw new Errors.HostError('invalid-snapshot', 'Cannot restore the snapshot.')
      return open(wasm, {
        policies,
        sandbox,
        handle,
        first: () => (phase === 2 ? 3 : 0),
        restored: phase === 2 ? 'paused' : 'waiting',
      })
    },
    start(options) {
      const { language = 'js', limits = {}, source, storageBytes = 1 << 20, stored = {} } = options
      const sandbox = options.sandbox ?? {}
      validate(sandbox)
      if (typeof source !== 'string') throw new TypeError('Expected cell source.')
      const start = language === 'ts' ? wasm.zcc_start_ts : wasm.zcc_start
      if (!start)
        throw new Errors.HostError(
          'unsupported-language',
          'TypeScript requires the TypeScript module.',
        )
      const context = JSON.stringify({
        all_tools: options.allTools,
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
      return open(wasm, {
        policies,
        sandbox,
        handle,
        first: () =>
          argument(wasm, {
            bytes: encoder.encode(context),
            use: (ptr, len) =>
              argument(wasm, {
                bytes: encoder.encode(source),
                use: (src, size) => start(handle, ptr, len, src, size),
              }),
          }),
      })
    },
  }
}
