/** Resolve host permissions before a guest can emit its first event. @module */
import * as Errors from '../Errors.js'
import type { CellOptions, exec, Json, Permissions, Providers, Tool } from '../Cell.js'

/** Only the checked callbacks and paths reach the Wasm bridge. */
export type Bound = Providers &
  Pick<Permissions, 'env' | 'net'> & {
    /** Host workspace roots after narrowing. */
    roots?: Permissions['fs']
  }

/** One program's captured policy and owner lifetime. */
export type Defaults = CellOptions & {
  /** Grants captured before the first await. */
  bound: Bound
  /** Owner cancellation also interrupts a running session. */
  signal: AbortSignal
  /** Only the owner installs callbacks. */
  tools: Readonly<Record<string, Tool>>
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

/** Capture host callbacks and apply the owner's grants. */
export function bind(input: Permissions, providers: Providers = {}): Bound {
  if (!providers || typeof providers !== 'object' || Array.isArray(providers)) deny()
  for (const key of Object.keys(providers))
    if (!['fs', 'clock', 'random', 'exchange'].includes(key)) deny()
  return grants(input, providers)
}

function grants(input: Permissions, providers: Providers, base?: Bound): Bound {
  if (!input || typeof input !== 'object' || Array.isArray(input)) deny()
  const result: Bound = {}
  for (const key of Object.keys(input)) {
    if (!['fs', 'net', 'env', 'exchange'].includes(key)) deny()
  }
  if (input.exchange !== undefined && typeof input.exchange !== 'boolean') deny()
  if (input.exchange) {
    if (typeof providers.exchange !== 'function') deny()
    result.exchange = providers.exchange
  }
  if (input.fs !== undefined) {
    if (!input.fs || typeof input.fs !== 'object' || Array.isArray(input.fs)) deny()
    const { read = [], write = [] } = input.fs
    const provider = providers.fs
    if (
      typeof provider !== 'function' ||
      !Array.isArray(read) ||
      !Array.isArray(write) ||
      Object.keys(input.fs).some((k) => k !== 'read' && k !== 'write')
    )
      deny()
    const roots = { read: read.map(path), write: write.map(path) }
    if (
      base &&
      (roots.read.some((p) => !inside(p, base.roots?.read)) ||
        roots.write.some((p) => !inside(p, base.roots?.write)))
    )
      deny()
    result.fs = provider
    result.roots = roots
  }
  if (input.net !== undefined) {
    if (!Array.isArray(input.net)) deny()
    const allow = [...input.net]
    for (const host of allow) {
      if (!/^[a-z0-9.-]+$/.test(host) || (base && !base.net?.includes(host))) deny()
    }
    result.net = allow
  }
  if (input.env !== undefined) {
    if (!Array.isArray(input.env)) deny()
    result.env = [...input.env]
    for (const name of result.env) {
      if (typeof name !== 'string' || (base && !base.env?.includes(name))) deny()
    }
  }
  // Removing external grants must not silently switch replay back to live draws.
  const { clock, random } = providers
  if (clock) {
    if (typeof clock.wall !== 'function' || typeof clock.monotonic !== 'function') deny()
    result.clock = { wall: clock.wall, monotonic: clock.monotonic }
  }
  if (random) {
    if (typeof random.bytes !== 'function' || typeof random.number !== 'function') deny()
    result.random = { bytes: random.bytes, number: random.number }
  }
  return result
}

function registry(input: NonNullable<exec.Options['tools']>, base?: exec.Options['tools']) {
  const tools = { ...input }
  for (const [name, handler] of Object.entries(tools)) {
    if (name === '__zembedFetch' || typeof handler !== 'function') deny()
    if (base && (!Object.hasOwn(base, name) || base[name] !== handler)) deny()
  }
  return tools
}

/** Capture configuration before the first await. */
export function defaults(options: Defaults): Defaults {
  if (options.image && options.module) deny()
  const config = { ...options }
  if (options.lib) config.lib = [...options.lib]
  config.tools = registry(options.tools)
  if (options.limits) {
    config.limits = { ...options.limits }
    for (const value of Object.values(config.limits))
      if (!Number.isSafeInteger(value) || value < 0) deny()
    const memory = config.limits.memoryBytes
    if (memory !== undefined && (memory < 1 << 20 || memory > 0xffffffff)) deny()
  }
  return config
}

/** An explicit map replaces inherited grants. Resource caps inherit field by field. */
export function resolve(base: Defaults, input: exec.Options): exec.Options & { bound: Bound } {
  if ('sandbox' in input || 'providers' in input) deny()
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
  const bound =
    input.permissions === undefined ? base.bound : grants(input.permissions, base.bound, base.bound)
  const tools = input.tools ? registry(input.tools, base.tools) : base.tools
  if (tools) options.tools = tools
  if (bound.net) options.tools = { ...tools, __zembedFetch: network(bound.net) }
  return { ...options, bound }
}

function network(allow: readonly string[]): Tool {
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

function file(policy: Bound, input: unknown): Json {
  const { fs: provider, roots: fs } = policy
  if (!fs || !provider) deny()
  if (!input || typeof input !== 'object' || !('op' in input)) deny()
  const op = input.op
  if (op === 'rename' && 'from' in input && 'to' in input) {
    const from = path(input.from)
    const to = path(input.to)
    if (!inside(from, fs.write) || !inside(to, fs.write)) deny()
    return provider({ op, from, to })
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
    return provider({ op, path: name })
  }
  if (!inside(name, fs.write)) deny()
  if (op === 'remove' || op === 'mkdir') return provider({ op, path: name })
  if ((op === 'write' || op === 'append') && 'data' in input && typeof input.data === 'string')
    return provider({ op, path: name, data: input.data })
  return deny()
}

/** Handle only known requests. Never forward arbitrary guest fields to a provider. */
export function dispatch(policy: Bound, request: unknown): Json {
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
    return { connected: !!policy.fs, env, append: true }
  }
  if (op === 'fs') return file(policy, input)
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
