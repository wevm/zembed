/**
 * Executes concurrent host work but delivers only one reply at each wait.
 * @module
 */
import type {
  Call,
  Cells,
  exec as automatic,
  Json,
  Output,
  Result,
  State,
  ActionHandler,
} from '../Cell.js'

type Reply = { id: number; value: Json } | { id: number; message: string }
type Run = automatic.Options & {
  admit?: (call: Call) => boolean
  onLimit?: (limit: 'operations' | 'outputBytes') => void
  routes: Readonly<Record<string, ActionHandler>>
}

const encoder = new TextEncoder()
const maxOutput = 16 << 20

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
  } catch {
    // Host exceptions can contain secrets. Only explicit cell.reject supplies a guest message.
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

// One consumer waits on the queue, not on each promise again after every reply.
function queue(options: Run) {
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

  function dispatch(state: State) {
    for (const call of state.events) {
      signal?.throwIfAborted()
      if (call.type === 'tool') {
        // Delivery runs independently of the other calls in this batch.
        active++
        void invoke(call, { signal: controller.signal, routes }).then(finish)
      } else if (call.type === 'timer') {
        const { id, delayMs } = call
        if (state.pending.some((item) => item.id === id))
          timers.set(
            id,
            timer(delayMs, () => push({ id, value: null })),
          )
      } else if (call.type === 'timer-cleared') {
        timers.get(call.id)?.()
        timers.delete(call.id)
      }
    }
  }

  return {
    close() {
      signal?.removeEventListener('abort', abort)
      for (const cancel of timers.values()) cancel()
      if (active) controller.abort()
    },
    async next(state: State) {
      dispatch(state)
      for (;;) {
        signal?.throwIfAborted()
        const reply = replies.shift()
        if (!reply) {
          await new Promise<void>((resolve) => {
            wake = resolve
          })
          wake = undefined
          continue
        }
        // A prior answer can clear a timer even after its host callback fired.
        if (!state.pending.some((call) => call.id === reply.id)) continue
        timers.delete(reply.id)
        return reply
      }
    },
  }
}

/** Keep the event loop responsive between slices and cancel unfinished work on exit. */
export async function run(spawn: Cells['spawn'], options: Run): Promise<Result> {
  const { limits, signal } = options
  signal?.throwIfAborted()
  const stored = new Map<string, Json>()
  const output: Output[] = []
  let bytes = 0
  function fail(limit: 'operations' | 'outputBytes', message: string): Result {
    options.onLimit?.(limit)
    return { error: { message }, output, status: 'failed', stored: Object.fromEntries(stored) }
  }
  const slice = limits?.slice ?? 0
  const cell = spawn({ ...options, limits: { ...limits, slice: slice === 0 ? 10_000 : slice } })
  let work: ReturnType<typeof queue> | undefined
  let nextYield = performance.now() + 4
  try {
    for (;;) {
      const { error, events, pending, status } = cell.state
      for (const event of events) {
        // Reserve the entire batch before dispatch. The guest cannot catch a host limit.
        if ((event.type === 'tool' || event.type === 'timer') && options.admit?.(event) === false)
          return fail('operations', 'Action budget exhausted.')
        options.onEvent?.(event)
        if (event.type === 'text' || event.type === 'image') {
          const value = event.type === 'text' ? event.text : event.dataUrl
          bytes += Math.max(1, encoder.encode(value).length)
          if (bytes > maxOutput) return fail('outputBytes', 'Output exceeds 16 MiB.')
          output.push(event)
        }
        if (event.type === 'store') stored.set(event.key, event.value)
      }
      if (status === 'done') return { output, status, stored: Object.fromEntries(stored) }
      if (status === 'failed') return { error, output, status, stored: Object.fromEntries(stored) }
      if (pending.length > 256) return fail('operations', 'More than 256 pending calls.')
      if (performance.now() >= nextYield || events.some((event) => event.type === 'yield')) {
        await new Promise<void>((resolve) => setTimeout(resolve, 0))
        nextYield = performance.now() + 4
      }
      signal?.throwIfAborted()
      if (status === 'paused') cell.proceed()
      else {
        work ??= queue(options)
        const reply = await work.next(cell.state)
        signal?.throwIfAborted()
        if ('message' in reply) cell.reject(reply)
        else cell.resolve(reply)
      }
    }
  } finally {
    work?.close()
    cell.close()
  }
}
