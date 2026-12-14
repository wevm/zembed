/** Resolve each hop through the stateless planner before claiming an effect. @module */
import type { Tool } from '../Cell.js'
import type * as Net from '../Net.js'
import { HostError, type Limits } from '../Os.js'
import * as Policy from './Policy.js'
import * as Wasm from './Wasm.js'

type Exports = {
  memory: WebAssembly.Memory
  znet_alloc(len: number): number
  znet_free(ptr: number, len: number): void
  znet_plan(ptr: number, len: number, out: number, cap: number): number
}
type Clock = Pick<Net.Hop, 'deadline' | 'signal'>
type Grants = { capabilities: { net: Net.Capabilities }; limits: Required<Limits> }
type Plan = Omit<Net.Hop, 'body' | keyof Clock> & { body: string; follow: boolean }
type Redirect = { bytes: number; location: string; status: number }

const decoder = new TextDecoder('utf-8', { fatal: true })
const encoder = new TextEncoder()

function plan(wasm: Exports, input: string) {
  if (input.length > 4 << 20) throw new HostError('limit')
  const bytes = encoder.encode(input)
  const ptr = wasm.znet_alloc(bytes.length)
  if (!ptr) throw new HostError('limit')
  // Hex may double a utility argument. Reserve room for escaping fields and URL resolution.
  const capacity = Math.min(4 << 20, 2 * bytes.length + 65536)
  const out = wasm.znet_alloc(capacity)
  try {
    if (!out) throw new HostError('limit')
    new Uint8Array(wasm.memory.buffer, ptr, bytes.length).set(bytes)
    const size = wasm.znet_plan(ptr, bytes.length, out, capacity)
    if (!size || size > capacity) throw new HostError('limit')
    return decoder.decode(new Uint8Array(wasm.memory.buffer, out, size))
  } finally {
    if (out) wasm.znet_free(out, capacity)
    wasm.znet_free(ptr, bytes.length)
  }
}

function bounded(n: number, max: number) {
  if (!Number.isSafeInteger(n) || n < 0 || n > max) throw new HostError('limit')
  return n
}

/** Encode a bounded body for the planner or journal, including on Node 24. */
export function hex(bytes: Uint8Array = new Uint8Array()) {
  if (!(bytes instanceof Uint8Array)) throw new HostError('invalid')
  bounded(bytes.length, 1 << 20)
  if (typeof Uint8Array.prototype.toHex === 'function')
    return Uint8Array.prototype.toHex.call(bytes)
  return Array.from(bytes, (n) => n.toString(16).padStart(2, '0')).join('')
}

/** Decode a hexadecimal body from the planner or journal. */
export function binary(body: string) {
  if (typeof Uint8Array.fromHex === 'function') return Uint8Array.fromHex(body)
  // Unlike fromHex, parseInt accepts a partial byte from a corrupt journal.
  if (body.length % 2 || /[^0-9a-fA-F]/.test(body)) throw new HostError('corrupt')
  const bytes = new Uint8Array(body.length / 2)
  for (let i = 0; i < bytes.length; i++) bytes[i] = parseInt(body.slice(2 * i, 2 * i + 2), 16)
  return bytes
}

function original(options: Net.Request, ioBytes: number) {
  const { maxRedirects = 5, maxRequestBytes = 65536, maxResponseBytes = 65536 } = options
  const limits = {
    maxRedirects: bounded(maxRedirects, 10),
    maxRequestBytes: Math.min(ioBytes, bounded(maxRequestBytes, 1 << 20)),
    maxResponseBytes: Math.min(ioBytes, bounded(maxResponseBytes, 1 << 20)),
  }
  if (options.argv !== undefined) {
    if ('url' in options || !Array.isArray(options.argv)) throw new HostError('invalid')
    return { ...limits, argv: [...options.argv], stdin: hex(options.stdin) }
  }
  const { body, follow = false, headers = [], method, url } = options
  return {
    ...limits,
    request: { url, method, headers: structuredClone(headers), body: hex(body), follow },
  }
}

function response(reply: Net.Reply, max: number): Net.Outcome {
  const { body, headers, protocol, reason, status } = reply
  if (
    !(body instanceof Uint8Array) ||
    !Array.isArray(headers) ||
    typeof protocol !== 'string' ||
    typeof reason !== 'string' ||
    !Number.isInteger(status) ||
    status < 100 ||
    status > 599
  )
    return { error: 'transport' }
  if (body.length > max || headers.length > 64) return { error: 'limit' }
  const copy: [string, string][] = []
  const fields = [protocol, reason]
  for (const pair of headers) {
    if (!Array.isArray(pair) || pair.length !== 2) return { error: 'transport' }
    const [name, value] = pair
    if (typeof name !== 'string' || typeof value !== 'string') return { error: 'transport' }
    copy.push([name, value])
    fields.push(name, value)
  }
  let remaining = 16384
  for (const field of fields) {
    if (field.length > remaining) return { error: 'limit' }
    remaining -= /[\u0080-\uffff]/.test(field) ? encoder.encode(field).length : field.length
    if (remaining < 0) return { error: 'limit' }
  }
  return {
    response: {
      body: new Uint8Array(body),
      headers: copy,
      protocol,
      reason,
      status,
    },
  }
}

function check(clock: Clock) {
  const { deadline, signal } = clock
  if (signal.aborted)
    throw new HostError(signal.reason?.name === 'TimeoutError' ? 'timeout' : 'cancelled')
  if (performance.now() >= deadline) throw new HostError('timeout')
}

// A cut claim or dispatch stays uncertain. No late reply may authorize another hop.
async function wait<T>(clock: Clock, operation: () => Promise<T>) {
  check(clock)
  const { signal } = clock
  const pending = operation()
  const stopped = Promise.withResolvers<never>()
  const abort = () => stopped.reject()
  if (signal.aborted) abort()
  else signal.addEventListener('abort', abort, { once: true })
  try {
    return await Promise.race([stopped.promise, pending])
  } finally {
    signal.removeEventListener('abort', abort)
    check(clock)
  }
}

async function send(host: Net.Host, hop: Net.Hop): Promise<Net.Outcome> {
  const { maxResponseBytes } = hop
  try {
    const reply = await wait(hop, () => host.fetch(hop))
    return response(reply, maxResponseBytes)
  } catch (error) {
    check(hop)
    if (error instanceof HostError) {
      const { code } = error
      if (code === 'limit' || code === 'timeout' || code === 'cancelled') return { error: code }
    }
    return { error: 'transport' }
  }
}

async function settle(
  host: Net.Host,
  options: { charge(): boolean; clock: Clock; effect: Net.Effect; plan: Plan },
) {
  const { clock, effect, plan } = options
  const claim = await wait(clock, () => host.claim(effect)).catch(() => {
    check(clock)
    throw new HostError('uncertain')
  })
  if (claim.status === 'conflict') throw new HostError('conflict')
  try {
    if (claim.status === 'saved') {
      if ('response' in claim.outcome)
        return response(claim.outcome.response, plan.maxResponseBytes)
      if (!['timeout', 'limit', 'transport', 'cancelled'].includes(claim.outcome.error))
        throw new HostError('uncertain')
      return claim.outcome
    }
    if (claim.status !== 'fresh') throw new HostError('uncertain')
    // A transport can retain the headers. Never lend it the machine's cached pairs.
    const { body, follow: _, headers, ...fields } = plan
    const hop = Object.freeze({ ...fields, body: binary(body), headers: copy(headers), ...clock })
    // Save a refusal too, rather than strand an unfulfilled claim in the journal.
    const outcome: Net.Outcome = options.charge() ? await send(host, hop) : { error: 'limit' }
    await wait(hop, () => {
      if ('error' in outcome) return host.finish(effect, { error: outcome.error })
      const { body, headers, ...fields } = outcome.response
      return host.finish(effect, {
        response: { body: body.slice(), headers: copy(headers), ...fields },
      })
    })
    return outcome
  } catch {
    check(clock)
    throw new HostError('uncertain')
  }
}

function copy(headers: Net.Headers): Net.Headers {
  return headers.map((pair) => [pair[0], pair[1]])
}

function guest(net: Net.Net, networkId: string): Tool | undefined {
  if (!Policy.networkId(networkId)) return undefined
  const deadline = performance.now() + 10000
  let used = false
  return async (url, options) => {
    if (used) throw new HostError('limit')
    used = true
    if (typeof url !== 'string') throw new HostError('invalid')
    const id = JSON.stringify([networkId, options.id])
    const reply = await net.request({
      deadline,
      follow: true,
      id,
      method: 'GET',
      signal: options.signal,
      url,
    })
    return { ...reply, body: [...reply.body], headers: reply.headers.map((pair) => [...pair]) }
  }
}

/** Load the planner only when the owner supplies transport and journal callbacks. */
export async function create(host: Net.Host, owner: AbortSignal) {
  if (
    typeof host.binding !== 'string' ||
    !host.binding ||
    !host.binding.isWellFormed() ||
    [host.claim, host.finish, host.fetch].some((fn) => typeof fn !== 'function')
  )
    throw new HostError('unsupported')
  const instance = await WebAssembly.instantiate(
    host.module ?? (await Wasm.compile('./zembed-net.wasm')),
  )
  const wasm = instance.exports as unknown as Exports

  // Keep the parsed plan private to this machine. Never reuse a claim or host reply.
  type Memo = { input: string; next: Plan; text: string }
  let last: Memo | undefined
  let requests = 0
  async function request(grants: Grants, options: Net.Request): Promise<Net.Response> {
    const { ioBytes, networkRequests } = grants.limits
    const { id, timeoutMs = 10000 } = options
    if (typeof id !== 'string' || !id || !id.isWellFormed() || encoder.encode(id).length > 256)
      throw new HostError('invalid')
    if (!bounded(timeoutMs, 60000)) throw new HostError('limit')
    const now = performance.now()
    const duration = Math.min(timeoutMs, (options.deadline ?? Infinity) - now)
    if (!(duration > 0)) throw new HostError('timeout')
    const signals = [owner, AbortSignal.timeout(Math.ceil(duration))]
    if (options.signal) signals.push(options.signal)
    const clock = { deadline: now + duration, signal: AbortSignal.any(signals) }
    const input = { ...grants.capabilities.net, ...original(options, ioBytes) }
    const previous: Redirect[] = []
    for (let hop = 0; hop <= input.maxRedirects; hop++) {
      check(clock)
      const key = JSON.stringify({ ...input, previous })
      const { next, text } = resolve(key)
      const outcome = await settle(host, {
        charge() {
          if (requests >= networkRequests) return false
          requests++
          return true
        },
        clock,
        effect: Object.freeze({
          binding: host.binding,
          ceiling: networkRequests,
          hop,
          id,
          plan: text,
        }),
        plan: next,
      })
      check(clock)
      if ('error' in outcome) throw new HostError(outcome.error)
      const reply = outcome.response
      const location = reply.headers.find((pair) => pair[0].toLowerCase() === 'location')?.[1]
      if (
        !next.follow ||
        location === undefined ||
        ![301, 302, 303, 307, 308].includes(reply.status)
      )
        return { ...reply, redirects: hop, url: next.url }
      previous.push({ bytes: reply.body.length, location, status: reply.status })
    }
    throw new HostError('redirect')
  }
  function resolve(input: string): Memo {
    if (last?.input === input) return last
    const text = plan(wasm, input)
    const next: Plan | { error: HostError['code'] } = JSON.parse(text)
    if ('error' in next) throw new HostError(next.error)
    const entry = { input, next, text }
    // Charge the parsed strings against the same 256 Ki code unit ceiling.
    last = input.length + 2 * text.length <= 256 << 10 ? entry : undefined
    return entry
  }
  return { guest, request }
}
