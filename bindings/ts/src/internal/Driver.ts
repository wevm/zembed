/**
 * Executes concurrent host work but delivers only one reply at each wait.
 * @module
 */
import * as Errors from '../Errors.js'
import type {
  Call,
  Cell,
  CellEvent,
  exec as automatic,
  Json,
  Log,
  Output,
  Result,
  State,
  ActionHandler,
} from '../Cell.js'

type Reply = { id: number; value: Json } | { id: number; message: string }
type Stop = Result extends infer R
  ? R extends unknown
    ? Omit<R, 'logs' | 'output' | 'stored' | 'value'>
    : never
  : never
/** Dispatch and resource accounting for one automatic turn and its descendants. */
export type Batch = {
  /** Reserve the call before dispatching any member of its batch. */
  admit(call: Call): 'denied' | 'invalid' | 'operations' | undefined
  /** Admission adds handlers to this turn's table before dispatch. */
  routes: Record<string, ActionHandler>
  /** Shared output count, borrowed Wasm budget and this run's event hook for its children. */
  shared: {
    charges: { output: number }
    notify?: ((event: CellEvent) => void) | undefined
    tree: number
  }
}
type Run = automatic.Options & Batch

const encoder = new TextEncoder()
const maxOutput = 16 << 20

/**
 * The output budget an event takes: its payload's UTF-8 bytes, at least one. Calls, stores,
 * cleared timers and yields take none. Zig's `Event.charge` counts the same bytes.
 */
export function charge(event: CellEvent): number {
  const payload = (() => {
    if (event.type === 'text' || event.type === 'log' || event.type === 'notice') return event.text
    if (event.type === 'image' || event.type === 'audio') return event.dataUrl
    if (event.type === 'message') return event.name + JSON.stringify(event.data)
    return undefined
  })()
  if (payload === undefined) return 0
  return Math.max(1, encoder.encode(payload).length)
}

/** The output budget a finished run's value takes: the UTF-8 bytes of its JSON text. */
export function chargeValue(value: Json): number {
  return encoder.encode(JSON.stringify(value)).length
}

async function invoke(
  call: Extract<Call, { type: 'tool' }>,
  options: { signal: AbortSignal; routes: Readonly<Record<string, ActionHandler>> },
): Promise<Reply> {
  const { id, input, name } = call
  const { signal, routes } = options
  try {
    const tool = Object.hasOwn(routes, name) && routes[name]
    if (typeof tool !== 'function') return { id, message: `Unknown tool: ${name}` }
    return { id, value: await tool(input, { id, signal }) }
  } catch (error) {
    // Host exceptions can contain secrets. Only an ActionError or cell.reject supplies a message.
    if (error instanceof Errors.ActionError) return { id, message: error.message }
    return { id, message: 'Tool failed' }
  }
}

// Web timers take a signed delay. A u32 delay needs at most three chunks.
function timer(delay: number, fire: () => void) {
  const max = 0x7fffffff
  let handle: ReturnType<typeof setTimeout>
  if (delay <= max) handle = setTimeout(fire, delay)
  else
    handle = setTimeout(() => {
      handle =
        delay <= 2 * max
          ? setTimeout(fire, delay - max)
          : setTimeout(() => {
              handle = setTimeout(fire, 1)
            }, max)
    }, max)
  return () => clearTimeout(handle)
}

/**
 * Run tool calls side by side and deliver their replies one at a time. One consumer waits on
 * the queue, not on each promise again after every reply.
 */
export function queue(options: Pick<Run, 'routes' | 'signal'>) {
  const { signal, routes } = options
  const controller = new AbortController()
  const timers = new Map<number, () => void>()
  const replies: Reply[] = []
  let active = 0
  let wake: (() => void) | undefined

  function abort() {
    controller.abort(signal?.reason)
    wake?.()
  }
  signal?.addEventListener('abort', abort, { once: true })

  function push(reply: Reply) {
    if (controller.signal.aborted) return
    replies.push(reply)
    wake?.()
  }

  function finish(reply: Reply) {
    active--
    push(reply)
  }

  function start(call: Extract<Call, { type: 'tool' }>) {
    // Delivery runs independently of the other calls in this batch.
    active++
    void invoke(call, { signal: controller.signal, routes }).then(finish)
  }

  function schedule(call: Extract<Call, { type: 'timer' }>) {
    const { id, delayMs } = call
    timers.set(
      id,
      timer(delayMs, () => push({ id, value: null })),
    )
  }

  function clear(id: number) {
    timers.get(id)?.()
    timers.delete(id)
  }

  // A prior answer can clear a timer even after its host callback fired.
  function take(pending: readonly Call[]) {
    for (;;) {
      const reply = replies.shift()
      if (!reply) return undefined
      if (!pending.some((call) => call.id === reply.id)) continue
      timers.delete(reply.id)
      return reply
    }
  }

  async function wait() {
    signal?.throwIfAborted()
    if (replies.length) return
    await new Promise<void>((resolve) => {
      wake = resolve
    })
    wake = undefined
  }

  return {
    /** Tool calls still running. */
    get active() {
      return active
    },
    clear,
    close() {
      signal?.removeEventListener('abort', abort)
      for (const cancel of timers.values()) cancel()
      timers.clear()
      if (active) controller.abort()
    },
    async next(state: State) {
      for (const call of state.events) {
        signal?.throwIfAborted()
        if (call.type === 'tool') start(call)
        else if (call.type === 'timer') {
          if (state.pending.some((item) => item.id === call.id)) schedule(call)
        } else if (call.type === 'timer-cleared') clear(call.id)
      }
      for (;;) {
        const reply = take(state.pending)
        if (reply) return reply
        await wait()
      }
    },
    schedule,
    start,
    take,
    /** Timers still scheduled. */
    get timers(): ReadonlySet<number> {
      return new Set(timers.keys())
    },
    wait,
  }
}

/** Keep the event loop responsive between slices and cancel unfinished work on exit. */
export async function run(
  spawn: (slice: number) => Cell | 'fuel' | 'memoryBytes',
  options: Run,
): Promise<Result> {
  const { limits, signal } = options
  // A child's messages reach this run's hook. The child already charged them.
  options.shared.notify = options.onEvent
  const cancelled: Result = { status: 'cancelled', output: [], logs: [], stored: {} }
  if (signal?.aborted) return cancelled
  const stored = new Map<string, Json>()
  const output: Output[] = []
  const logs: Log[] = []
  // Every stop keeps the output and logs before it. Only a session turn has stored values.
  // The wire order is status, its detail, output, logs, stored, then value, as Rust and Zig
  // write it.
  function stop(end: Stop, value?: Json): Result {
    const kept = value === undefined ? {} : { value }
    return { ...end, output, logs, stored: Object.fromEntries(stored), ...kept } as Result
  }
  const slice = limits?.slice ?? 0
  // An oversized first report stops the run as one after a wait does.
  const cell = (() => {
    try {
      return spawn(slice || 10_000)
    } catch (error) {
      if (error instanceof Errors.HostError && error.code === 'report-limit') return 'outputBytes'
      throw error
    }
  })()
  if (typeof cell === 'string') return stop({ status: 'limited', limit: cell })
  let work: ReturnType<typeof queue> | undefined
  let nextYield = performance.now() + 4
  try {
    for (;;) {
      const state = cell.state
      const { events, pending, status } = state
      for (const event of events) {
        // Reserve the entire batch before dispatch. The guest cannot catch a host limit.
        if (pending.length <= 256 && (event.type === 'tool' || event.type === 'timer')) {
          const refusal = options.admit(event)
          const tool = event.type === 'tool' ? event.name : 'setTimeout'
          if (refusal === 'operations') return stop({ status: 'limited', limit: refusal })
          if (refusal === 'denied') return stop({ status: 'denied', tool })
          if (refusal === 'invalid')
            return stop({ status: 'failed', error: { message: `Invalid ${tool} request.` } })
        }
        options.onEvent?.(event)
        const bytes = charge(event)
        if (bytes > maxOutput - options.shared.charges.output)
          return stop({ status: 'limited', limit: 'outputBytes' })
        options.shared.charges.output += bytes
        // Messages and notices share the output budget but never enter the result.
        if (event.type === 'text' || event.type === 'image' || event.type === 'audio')
          output.push(event)
        if (event.type === 'log') logs.push({ level: event.level, text: event.text })
        if (event.type === 'store') stored.set(event.key, event.value)
      }
      if (state.status === 'ok') {
        if (state.value === undefined) return stop({ status: 'ok' })
        // A finished run's value shares the output budget, as the report's other payloads do.
        const bytes = chargeValue(state.value)
        if (bytes > maxOutput - options.shared.charges.output)
          return stop({ status: 'limited', limit: 'outputBytes' })
        options.shared.charges.output += bytes
        return stop({ status: 'ok' }, state.value)
      }
      if (state.status === 'failed') return stop({ status: 'failed', error: state.error })
      if (state.status === 'limited') return stop({ status: 'limited', limit: state.limit })
      if (pending.length > 256) return stop({ status: 'limited', limit: 'operations' })
      if (performance.now() >= nextYield || events.some((event) => event.type === 'yield')) {
        await new Promise<void>((resolve) => setTimeout(resolve, 0))
        nextYield = performance.now() + 4
      }
      if (signal?.aborted) return cancelled
      if (status === 'paused') cell.proceed()
      else {
        work ??= queue(options)
        const reply = await work.next(cell.state)
        if (signal?.aborted) return cancelled
        if ('message' in reply) cell.reject(reply)
        else cell.resolve(reply)
      }
    }
  } catch (error) {
    // Cancellation and an oversized report end the run. Other host failures still throw.
    if (signal?.aborted) return cancelled
    if (error instanceof Errors.HostError && error.code === 'report-limit')
      return { status: 'limited', limit: 'outputBytes', output: [], logs: [], stored: {} }
    throw error
  } finally {
    work?.close()
    cell.close()
  }
}
