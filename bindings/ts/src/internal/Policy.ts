/** Resolve host permissions before a guest can emit its first event. @module */
import * as Errors from '../Errors.js'
import type { CellOptions, exec, Json, Sandbox, ActionHandler } from '../Cell.js'
import type { Batch } from './Driver.js'

/** One tool's captured policy and owner lifetime. */
export type Defaults = CellOptions & {
  /** Capture the active volume after both images initialize. */
  bindings(): { names: string[]; fs: NonNullable<Sandbox['fs']>; cwd: string }
  /** Owner cancellation also interrupts a running session. */
  signal: AbortSignal
  /** Bind tool calls to one turn's grants and budget. */
  routes(options: exec.Options): Batch
}

function deny(): never {
  throw new Errors.HostError('invalid-policy', 'Invalid or expanded runtime policy.')
}

function path(value: unknown): string {
  if (typeof value !== 'string' || !value.startsWith('/') || /[\\\0]/.test(value)) deny()
  if (
    value !== '/' &&
    value
      .slice(1)
      .split('/')
      .some((part) => !part || part === '.' || part === '..')
  )
    deny()
  if (value === '/tmp' || value.startsWith('/tmp/')) deny()
  return value
}

function inside(name: string, roots: readonly string[] = []) {
  return roots.some((root) => root === '/' || name === root || name.startsWith(`${root}/`))
}

function grants(input: Sandbox, base?: Sandbox): Sandbox {
  const result: Sandbox = {}
  for (const key of Object.keys(input)) {
    if (!['fs', 'net', 'env', 'clock', 'random', 'exchange'].includes(key)) deny()
  }
  if (input.exchange !== undefined) {
    if (typeof input.exchange !== 'function' || (base && input.exchange !== base.exchange)) deny()
    result.exchange = input.exchange
  }
  if (input.fs) {
    const { provider, read = [], write = [] } = input.fs
    if (typeof provider !== 'function' || (base && provider !== base.fs?.provider)) deny()
    const fs = { provider, read: read.map(path), write: write.map(path) }
    if (
      base &&
      (fs.read.some((p) => !inside(p, base.fs?.read)) ||
        fs.write.some((p) => !inside(p, base.fs?.write)))
    )
      deny()
    result.fs = fs
  }
  if (input.net) {
    const allow = [...input.net.allow]
    for (const host of allow) {
      if (!/^[a-z0-9.-]+$/.test(host) || (base && !base.net?.allow.includes(host))) deny()
    }
    result.net = { allow }
  }
  if (input.env) {
    result.env = [...input.env]
    for (const name of result.env) {
      if (typeof name !== 'string' || (base && !base.env?.includes(name))) deny()
    }
  }
  // Removing external grants must not silently switch replay back to live draws.
  const clock = input.clock ?? base?.clock
  const random = input.random ?? base?.random
  if (clock) {
    if (base && (clock.wall !== base.clock?.wall || clock.monotonic !== base.clock?.monotonic))
      deny()
    result.clock = { wall: clock.wall, monotonic: clock.monotonic }
  }
  if (random) {
    if (base && (random.bytes !== base.random?.bytes || random.number !== base.random?.number))
      deny()
    result.random = { bytes: random.bytes, number: random.number }
  }
  return result
}

/** Capture configuration before the first await. */
export function defaults(options: Defaults): Defaults {
  if (options.image && options.module) deny()
  const config = { ...options }
  if (options.lib) config.lib = [...options.lib]
  config.typescript ??= !options.image && !options.module
  config.sandbox = grants(options.sandbox ?? {})
  if (options.limits) {
    config.limits = { ...options.limits }
    for (const value of Object.values(config.limits))
      if (!Number.isSafeInteger(value) || value < 0) deny()
    const memory = config.limits.memoryBytes
    if (memory !== undefined && (memory < 1 << 20 || memory > 0xffffffff)) deny()
  }
  return config
}

/** An explicit list replaces inherited grants. Resource caps inherit field by field. */
export function resolve(base: Defaults, input: exec.Options): exec.Options {
  // Ignoring an obsolete allowlist would grant every inherited tool.
  if ('programs' in input) deny()
  if (input.tools !== undefined && !Array.isArray(input.tools)) deny()
  const options = { ...input }
  const limits = { ...base.limits, ...input.limits }
  if (limits.memoryBytes !== undefined && limits.memoryBytes > 0xffffffff)
    throw new Errors.HostError('invalid-limit', 'Invalid cell limit.')
  if (limits.memoryBytes !== undefined && limits.memoryBytes < 1 << 20) deny()
  if (base.limits?.maxChecks && (!limits.maxChecks || limits.maxChecks > base.limits.maxChecks))
    deny()
  if (base.limits?.slice && (!limits.slice || limits.slice > base.limits.slice)) deny()
  if (
    base.limits?.memoryBytes !== undefined &&
    (limits.memoryBytes ?? Infinity) > base.limits.memoryBytes
  )
    deny()
  options.limits = limits
  const sandbox = input.sandbox ? grants(input.sandbox, base.sandbox) : base.sandbox
  if (sandbox) options.sandbox = sandbox
  return options
}

/** Keep HTTPS tied to the session's narrowed policy. */
export function routes(base: Defaults, options: exec.Options) {
  const batch = base.routes(options)
  const net = base.sandbox?.net
  if (net) batch.routes.__zembedFetch = network(net.allow)
  return batch
}

function network(allow: readonly string[]): ActionHandler {
  return async (input, options) => {
    if (!input || typeof input !== 'object' || !('url' in input) || typeof input.url !== 'string')
      deny()
    let url = new URL(input.url)
    for (let i = 0; i < 6; i++) {
      if (
        url.protocol !== 'https:' ||
        url.port ||
        url.username ||
        url.password ||
        !allow.includes(url.hostname)
      )
        deny()
      const response = await fetch(url, {
        credentials: 'omit',
        redirect: 'manual',
        signal: options.signal,
      })
      const location = response.headers.get('location')
      if (location && [301, 302, 303, 307, 308].includes(response.status)) {
        await response.body?.cancel()
        url = new URL(location, url)
        continue
      }
      const reader = response.body?.getReader()
      const decoder = new TextDecoder()
      let body = ''
      let left = 1 << 20
      while (reader) {
        const chunk = await reader.read()
        if (chunk.done) break
        left -= chunk.value.length
        if (left < 0) {
          await reader.cancel()
          deny()
        }
        body += decoder.decode(chunk.value, { stream: true })
      }
      return { body: body + decoder.decode(), status: response.status }
    }
    return deny()
  }
}

function file(fs: NonNullable<Sandbox['fs']>, input: unknown): Json {
  if (!input || typeof input !== 'object' || !('op' in input)) deny()
  const op = input.op
  if (op === 'rename' && 'from' in input && 'to' in input) {
    const from = path(input.from)
    const to = path(input.to)
    if (!inside(from, fs.write) || !inside(to, fs.write)) deny()
    return fs.provider({ op, from, to })
  }
  if (!('path' in input)) deny()
  const name = path(input.path)
  if (op === 'read' || op === 'list') {
    if (!inside(name, fs.read)) {
      if (
        op === 'read' &&
        [...(fs.read ?? []), ...(fs.write ?? [])].some((root) => root.startsWith(`${name}/`))
      )
        return { kind: 'dir' }
      deny()
    }
    return fs.provider({ op, path: name })
  }
  if (!inside(name, fs.write)) deny()
  if (op === 'remove' || op === 'mkdir') return fs.provider({ op, path: name })
  if ((op === 'write' || op === 'append') && 'data' in input && typeof input.data === 'string')
    return fs.provider({ op, path: name, data: input.data })
  return deny()
}

/** Handle only known requests. Never forward arbitrary guest fields to a provider. */
export function dispatch(
  policy: Sandbox & { cwd?: string; entropy?: false },
  request: unknown,
): Json {
  if (!Array.isArray(request) || request.length !== 2) deny()
  const op: unknown = request[0]
  const input: unknown = request[1]
  if (op === 'policy') return { clock: !!policy.clock, random: !!policy.random }
  if (op === 'info') {
    const env: Record<string, string> = Object.create(null)
    for (const name of policy.env ?? []) {
      const value = globalThis.process?.env?.[name]
      if (value !== undefined) env[name] = value
    }
    return { connected: !!policy.fs, env, append: true, ...(policy.cwd && { cwd: policy.cwd }) }
  }
  if (op === 'fs' && policy.fs) return file(policy.fs, input)
  if (op === 'exchange' && policy.exchange && typeof input === 'string') {
    const reply = policy.exchange(input)
    if (typeof reply !== 'string') deny()
    return reply
  }
  if (
    op === 'bytes' &&
    typeof input === 'number' &&
    Number.isSafeInteger(input) &&
    input >= 0 &&
    input <= 65536
  ) {
    // A fresh run has no providers, so it never samples host entropy, as on Rust and Zig.
    if (!policy.random && policy.entropy === false) deny()
    const bytes = policy.random
      ? policy.random.bytes(input)
      : crypto.getRandomValues(new Uint8Array(input))
    if (!(bytes instanceof Uint8Array) || bytes.length !== input) deny()
    return [...bytes]
  }
  if ((op === 'wall' || op === 'monotonic') && policy.clock) {
    const value = policy.clock[op]()
    if (Number.isFinite(value)) return value
  }
  if (op === 'random' && policy.random) {
    const value = policy.random.number()
    if (value >= 0 && value < 1) return value
  }
  return deny()
}
