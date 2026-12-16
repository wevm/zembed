/** Resolve host permissions before a guest can emit its first event. @module */
import * as Errors from '../Errors.js'
import type { CellOptions, exec, Json, ActionHandler } from '../Cell.js'
import type { Batch } from './Driver.js'
import type * as Journal from './Journal.js'

/** One tool's captured policy and owner lifetime. */
export type Defaults = CellOptions & {
  /** The sandbox's clock, which every cell reads instead of the host's. */
  clock?: { monotonic: () => number; wall: () => number } | undefined
  /** The sandbox's numbers and bytes, which every cell draws instead of the host's. */
  random?:
    | { bytes: (length: number) => Uint8Array; number?: (() => number) | undefined }
    | undefined
  /** Capture the active volume after both images initialize. */
  bindings(): {
    names: string[]
    fs: Workspace
    cwd: string
    env: Readonly<Record<string, string>>
    tools: Tools
  }
  /** Owner cancellation also interrupts a running session. */
  signal: AbortSignal
  /** Bind tool calls to one turn's grants and budget. */
  routes(options: exec.Options): Batch
}

/**
 * One request from the Node image's synchronous filesystem adapter. Payloads use base64, and
 * `time` carries the cell's clock in milliseconds.
 */
export type FileRequest =
  | { op: 'list' | 'mkdir' | 'read' | 'remove'; path: string; time?: number | undefined }
  | { data: string; op: 'append' | 'write'; path: string; time?: number | undefined }
  | { from: string; op: 'link' | 'rename'; time?: number | undefined; to: string }
  | { mode: number; op: 'chmod'; path: string; time?: number | undefined }
  | { gid: number; op: 'chown'; path: string; time?: number | undefined; uid: number }
  | {
      atime: number
      mtime: number
      op: 'lutimes' | 'utimes'
      path: string
      time?: number | undefined
    }
  | { op: 'symlink'; path: string; target: string; time?: number | undefined }

/** The private volume's provider for Node `fs`, confined to its read and write roots. */
export type Workspace = {
  provider: (request: FileRequest) => Json
  read?: readonly string[]
  write?: readonly string[]
}

/** Granted synchronous actions by tool and action name. */
export type Tools = Readonly<Record<string, Readonly<Record<string, (input: Json) => unknown>>>>

/** A cell's bridge policy: its grants and the host values it reads. */
export type Bound = {
  cwd?: string
  fs?: Workspace | undefined
  env?: Readonly<Record<string, string>>
  random?: Defaults['random']
  tools?: Tools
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

/** Capture configuration before the first await. */
export function defaults(options: Defaults): Defaults {
  const config = { ...options }
  if (options.image) config.image = options.image.slice()
  if (options.lib) config.lib = [...options.lib]
  config.typescript ??= !options.module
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
  // A module is TypeScript unless the call or the sandbox opts out.
  options.typescript = input.typescript ?? base.typescript === true
  return options
}

/** Bind one turn's tool calls. */
export function routes(base: Defaults, options: exec.Options) {
  return base.routes(options)
}

/** A run with a name journals each hop under its fetch call and hop index. */
export type Receipts = { journal: Journal.Journal; next: () => number; run: string }

/**
 * Simple HTTPS GET to exact hostnames. Each hop, including every redirect, passes the grant
 * check before the transport sees it. With a record, each hop is claimed before it goes out
 * and finished after its reply, so a rerun returns saved replies and never resends a hop
 * whose reply was lost. The Zig and Rust hosts apply the same rules.
 */
export function network(
  allow: readonly string[],
  transport: (request: Request) => Promise<Response>,
  record?: Receipts,
): ActionHandler {
  const refuse = (reason: 'Conflict' | 'Denied' | 'Limit' | 'Uncertain'): never => {
    throw new Errors.ActionError(reason)
  }
  async function send(request: Request): Promise<Journal.Outcome> {
    const response = await transport(request)
    const location = response.headers.get('location')
    if (location && [301, 302, 303, 307, 308].includes(response.status)) {
      await response.body?.cancel()
      return { body: new Uint8Array(), location, status: response.status }
    }
    const reader = response.body?.getReader()
    const chunks: Uint8Array[] = []
    let size = 0
    while (reader) {
      const chunk = await reader.read()
      if (chunk.done) break
      size += chunk.value.length
      if (size > 1 << 20) {
        await reader.cancel()
        return refuse('Limit')
      }
      chunks.push(chunk.value)
    }
    const body = new Uint8Array(size)
    for (let offset = 0, i = 0; i < chunks.length; offset += chunks[i]!.length, i++)
      body.set(chunks[i]!, offset)
    return { body, location: null, status: response.status }
  }
  async function hop(url: URL, index: number, sequence: number | undefined, signal: AbortSignal) {
    const request = new Request(url, { credentials: 'omit', redirect: 'manual', signal })
    if (!record || sequence === undefined) return send(request)
    const effect = { hop: index, run: record.run, sequence, url: url.href }
    const claim = await record.journal.claim(effect).catch(() => ({ status: 'uncertain' }) as const)
    if (claim.status === 'saved') return claim.outcome
    if (claim.status === 'conflict') return refuse('Conflict')
    if (claim.status === 'limit') return refuse('Limit')
    if (claim.status === 'uncertain') return refuse('Uncertain')
    const outcome = await send(request)
    await record.journal.finish(effect, outcome).catch(() => refuse('Uncertain'))
    return outcome
  }
  return async (input, options) => {
    if (!input || typeof input !== 'object' || !('url' in input) || typeof input.url !== 'string')
      return refuse('Denied')
    let url = URL.parse(input.url) ?? refuse('Denied')
    const sequence = record?.next()
    // Five redirects at most, as the Zig and Rust hosts count them.
    for (let index = 0; index < 6; index++) {
      if (
        url.protocol !== 'https:' ||
        url.port ||
        url.username ||
        url.password ||
        !allow.includes(url.hostname)
      )
        return refuse('Denied')
      const outcome = await hop(url, index, sequence, options.signal)
      if (outcome.location !== null) {
        url = URL.parse(outcome.location, url) ?? refuse('Denied')
        continue
      }
      return { body: new TextDecoder().decode(outcome.body), status: outcome.status }
    }
    return refuse('Denied')
  }
}

function number(value: unknown): number {
  if (typeof value !== 'number' || !Number.isFinite(value)) deny()
  return value
}

function id(value: unknown): number {
  const n = number(value)
  if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) deny()
  return n
}

function file(fs: Workspace, input: unknown): Json {
  if (!input || typeof input !== 'object' || !('op' in input)) deny()
  const op = input.op
  const time = 'time' in input && input.time !== undefined ? number(input.time) : undefined
  const at = time === undefined ? {} : { time }
  if ((op === 'rename' || op === 'link') && 'from' in input && 'to' in input) {
    const from = path(input.from)
    const to = path(input.to)
    if (!inside(from, fs.write) || !inside(to, fs.write)) deny()
    return fs.provider({ op, from, to, ...at })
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
  if (op === 'remove' || op === 'mkdir') return fs.provider({ op, path: name, ...at })
  if ((op === 'write' || op === 'append') && 'data' in input && typeof input.data === 'string')
    return fs.provider({ op, path: name, data: input.data, ...at })
  if (op === 'chmod' && 'mode' in input)
    return fs.provider({ op, path: name, mode: id(input.mode), ...at })
  if (op === 'chown' && 'uid' in input && 'gid' in input)
    return fs.provider({ op, path: name, uid: id(input.uid), gid: id(input.gid), ...at })
  if ((op === 'utimes' || op === 'lutimes') && 'atime' in input && 'mtime' in input)
    return fs.provider({
      op,
      path: name,
      atime: number(input.atime),
      mtime: number(input.mtime),
      ...at,
    })
  if (op === 'symlink' && 'target' in input && typeof input.target === 'string')
    return fs.provider({ op, path: name, target: input.target, ...at })
  return deny()
}

// A reply wraps the value, so a handler's own null stays distinct from a denial.
function tool(tools: Tools | undefined, input: unknown): Json {
  if (!Array.isArray(input) || input.length !== 3) deny()
  const [name, action, value] = input as [unknown, unknown, Json]
  if (typeof name !== 'string' || typeof action !== 'string') deny()
  const actions = tools && Object.hasOwn(tools, name) ? tools[name] : undefined
  const handler = actions && Object.hasOwn(actions, action) ? actions[action] : undefined
  if (!handler) deny()
  try {
    const result = handler(value)
    if (result instanceof Promise || result === undefined) return { failed: true }
    return { value: result as Json }
  } catch {
    return { failed: true }
  }
}

/** Handle only known requests. Never forward arbitrary guest fields to a provider. */
export function dispatch(policy: Bound, request: unknown): Json {
  if (!Array.isArray(request) || request.length !== 2) deny()
  const op: unknown = request[0]
  const input: unknown = request[1]
  if (op === 'info') {
    const env = { ...policy.env }
    return { connected: !!policy.fs, env, append: true, ...(policy.cwd && { cwd: policy.cwd }) }
  }
  if (op === 'fs' && policy.fs) return file(policy.fs, input)
  if (op === 'tool') return tool(policy.tools, input)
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
  return deny()
}
