/** Drive bounded jobs through the private scheduler ABI. @module */
import type * as Fs from 'node:fs'
import type {
  Action,
  Commands,
  Context,
  FileReply,
  Invocation,
  Job,
  Options,
  Result,
} from '../Command.js'
import type { Net } from '../Net.js'
import { type Capabilities, HostError, type Limits } from '../Os.js'
import type { Command } from '../programs/index.js'
import type { View } from './Files.js'
import * as Policy from './Policy.js'
import * as Wasm from './Wasm.js'

type Exports = {
  jobs_buffer(handle: number): number
  jobs_cancel(handle: number): void
  jobs_clock(handle: number, granted: number, timerMs: number): number
  jobs_complete(handle: number, slot: number, id: number, tag: number, length: number): number
  jobs_free(handle: number): void
  jobs_limits(
    handle: number,
    pipe: number,
    output: number,
    io: number,
    read: number,
    write: number,
  ): number
  jobs_new(fuel: number, memoryBytes: number): number
  jobs_next(handle: number): number
  jobs_reply(handle: number, length: number): void
  jobs_start(handle: number, length: number): number
  jobs_state(handle: number): number
  jobs_utilities(handle: number): void
  jobs_wake(handle: number): void
  memory: WebAssembly.Memory
}
type Grants = {
  capabilities: Capabilities
  clock: boolean
  files?: View
  limits: Required<Limits>
  net: Net
  readTmp: boolean
  writeTmp: boolean
}
type Registry = ReadonlyMap<string, Command['run'] | 'network'>
type Run = {
  controller: AbortController
  exchange?: { deadline: number; id: string; net: Net }
  files?: View
  handle: number
  wasm: Exports
}

const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })
const encoder = new TextEncoder()
const statuses = ['exited', 'failed', 'limited', 'cancelled', 'uncertain'] as const

function buffer(run: Run) {
  const at = run.wasm.jobs_buffer(run.handle) >>> 0
  return new DataView(run.wasm.memory.buffer, at, 256 << 10)
}

function writer(run: Run) {
  const view = buffer(run)
  const slab = new Uint8Array(view.buffer, view.byteOffset, view.byteLength)
  let at = 0
  function word(n: number) {
    if (!Number.isInteger(n) || n < 0 || n > 0xffffffff) throw new HostError('invalid-range')
    if (at + 4 > slab.length) throw new HostError('limit')
    view.setUint32(at, n, true)
    at += 4
  }
  function bytes(value: Uint8Array) {
    if (!(value instanceof Uint8Array)) throw new HostError('unsupported')
    word(value.length)
    if (value.length > slab.length - at) throw new HostError('limit')
    slab.set(value, at)
    at += value.length
  }
  function text(value: string) {
    if (typeof value !== 'string' || !value.isWellFormed()) throw new HostError('invalid-text')
    const { read, written } = encoder.encodeInto(value, slab.subarray(at + 4))
    if (read !== value.length) throw new HostError('limit')
    word(written)
    at += written
  }
  function invocation(input: Invocation) {
    const { args = [], name } = input
    if (!name || !Array.isArray(args)) throw new HostError('unsupported')
    text(name)
    word(args.length)
    for (const arg of args) text(arg)
  }
  return { bytes, invocation, length: () => at, text, word }
}

function reader(run: Run) {
  const view = buffer(run)
  let at = 0
  function word() {
    const n = view.getUint32(at, true)
    at += 4
    return n
  }
  function bytes() {
    const size = word()
    if (size > view.byteLength - at) throw new HostError('limit')
    const value = new Uint8Array(view.buffer, view.byteOffset + at, size)
    at += size
    return value
  }
  function fuel() {
    const n = view.getFloat64(at, true)
    at += 8
    return n
  }
  function file(): FileReply | undefined {
    switch (word()) {
      case 0:
        return undefined
      case 1:
        return { bytes: bytes().slice(), type: 'ok' }
      case 2:
        return { type: 'missing' }
      case 3:
        return { type: 'denied' }
      case 4:
        return { type: 'uncertain' }
      default:
        throw new HostError('unsupported')
    }
  }
  return { bytes, file, fuel, text: () => decoder.decode(bytes()), word }
}

function receipt(run: Run): Result {
  const { bytes, fuel, word } = reader(run)
  const status = statuses[word()]
  if (!status) throw new HostError('unsupported')
  const code = word()
  const truncated = Boolean(word())
  const result = { fuel: fuel(), stdout: bytes().slice(), stderr: bytes().slice(), truncated }
  return status === 'exited' ? { ...result, code, status } : { ...result, status }
}

function reply(run: Run, action: Action) {
  const out = writer(run)
  switch (action.type) {
    case 'yield':
      out.word(0)
      break
    case 'fail':
      out.word(1)
      break
    case 'exit':
      out.word(2)
      out.word(action.code)
      break
    case 'read':
      out.word(3)
      out.word(action.size)
      break
    case 'stderr':
    case 'stdout':
      out.word(action.type === 'stdout' ? 4 : 5)
      out.bytes(action.bytes)
      break
    case 'pipeline':
      if (!Array.isArray(action.commands)) throw new HostError('unsupported')
      out.word(6)
      out.word(action.commands.length)
      for (const command of action.commands) out.invocation(command)
      break
    case 'file':
      out.word(7)
      out.word(action.id)
      out.word(['read', 'write', 'append'].indexOf(action.kind))
      out.text(action.path)
      out.bytes(action.data ?? new Uint8Array())
      break
    default:
      throw new HostError('unsupported')
  }
  return out.length()
}

function poll(run: Run, commands: Registry) {
  const { bytes, file, text, word } = reader(run)
  word() // The scheduler selects the slot for jobs_state.
  const initial = Boolean(word())
  const count = word()
  const code = word()
  const eof = Boolean(word())
  const broken = Boolean(word())
  const name = text()
  const args: string[] = []
  for (let left = word(); left > 0; left--) args.push(text())
  const input = bytes().slice()
  const response = file()
  const pointer = run.wasm.jobs_state(run.handle) >>> 0
  if (!pointer) throw new HostError('unsupported')
  // A callback may retain arrays or start another job that grows linear memory.
  const state = new Uint8Array(run.wasm.memory.buffer, pointer, 65536).slice()
  const context: Context = {
    args,
    broken,
    code,
    count,
    eof,
    initial,
    input,
    name,
    ...(response && { reply: response }),
    state,
  }
  try {
    const handler = commands.get(name)
    if (typeof handler !== 'function') throw new HostError('denied')
    const action = handler(context)
    new Uint8Array(run.wasm.memory.buffer, pointer, 65536).set(state)
    return reply(run, action)
  } catch {
    // Never pass host exceptions or malformed actions to a descendant.
    return reply(run, { type: 'fail' })
  }
}

function start(run: Run, options: start.Options) {
  const { commands, input, policy, stdin } = options
  const allowed = policy.capabilities.commands ?? []
  const { ioBytes, outputBytes, pipeBytes, timerMs } = policy.limits
  if (
    run.wasm.jobs_limits(
      run.handle,
      pipeBytes,
      outputBytes,
      ioBytes,
      Number(policy.readTmp),
      Number(policy.writeTmp),
    ) !== 0 ||
    run.wasm.jobs_clock(run.handle, Number(policy.clock), timerMs) !== 0
  )
    throw new HostError('limit')
  const out = writer(run)
  out.word(allowed.length)
  for (const name of allowed) {
    const handler = commands.get(name)
    if (handler === 'network') out.word(4)
    else out.word(handler ? 0 : 1)
    out.text(name)
  }
  out.invocation(input)
  out.bytes(stdin)
  const status = run.wasm.jobs_start(run.handle, out.length())
  if (status === 2) throw new HostError('not-found')
  if (status === 3) throw new HostError('limit')
  if (status === 4) throw new HostError('denied')
  if (status !== 0) throw new HostError('unsupported')
}

declare namespace start {
  type Options = {
    commands: Registry
    input: Invocation
    policy: Grants
    stdin: Uint8Array
  }
}

function complete(run: Run) {
  const { bytes, word } = reader(run)
  const slot = word()
  const id = word()
  // Only scheduler requests carry workspace operations. Custom actions stay scratch-only.
  const kind = (['read', 'write', 'append', 'rename', 'rm', 'list'] as const)[word()]
  if (!kind) throw new HostError('unsupported')
  const path = bytes()
  const data = bytes()
  const response = run.files?.job({ data, kind, path }) ?? { type: 'denied' }
  const tag = ['ok', 'missing', 'denied', 'uncertain'].indexOf(response.type) + 1
  const length = response.type === 'ok' ? response.bytes.length : 0
  if (response.type === 'ok' && length) {
    const view = buffer(run)
    new Uint8Array(view.buffer, view.byteOffset, length).set(response.bytes)
  }
  if (run.wasm.jobs_complete(run.handle, slot, id, tag, length)) throw new HostError('unsupported')
}

async function exchange(run: Run) {
  const access = run.exchange
  if (!access) return reply(run, { type: 'fail' })
  delete run.exchange
  const { bytes, text, word } = reader(run)
  const maxBodyBytes = word()
  const argv = [text()]
  for (let left = word(); left > 0; left--) argv.push(text())
  try {
    const response = await access.net.request({
      argv,
      deadline: access.deadline,
      id: access.id,
      maxRequestBytes: maxBodyBytes,
      maxResponseBytes: maxBodyBytes,
      signal: run.controller.signal,
      stdin: bytes().slice(),
    })
    // Another job may grow memory while the exchange waits.
    const out = writer(run)
    out.word(8)
    out.word(response.status)
    out.bytes(response.body)
    return out.length()
  } catch (error) {
    const out = writer(run)
    if (error instanceof HostError && error.code === 'limit') out.word(9)
    else if (error instanceof HostError && error.code === 'uncertain') out.word(10)
    else out.word(1)
    return out.length()
  }
}

function delay(run: Run) {
  const { signal } = run.controller
  const ms = reader(run).word()
  return new Promise<void>((resolve) => {
    const timer = setTimeout(finish, ms)
    function finish() {
      clearTimeout(timer)
      signal.removeEventListener('abort', finish)
      resolve()
    }
    signal.addEventListener('abort', finish)
  })
}

async function drive(run: Run, commands: Registry) {
  const { handle, wasm } = run
  // Let the caller cancel before the first callback, then yield between bounded slices.
  await Promise.resolve()
  let nextYield = performance.now() + 8
  while (!run.controller.signal.aborted) {
    const status = wasm.jobs_next(handle)
    if (status === 0) return receipt(run)
    if (status === 1 || status === 5) {
      const length = status === 5 ? await exchange(run) : poll(run, commands)
      if (run.controller.signal.aborted) break
      wasm.jobs_reply(handle, length)
    } else if (status === 3) complete(run)
    else if (status === 6) {
      await delay(run)
      if (run.controller.signal.aborted) break
      wasm.jobs_wake(handle)
      nextYield = performance.now() + 8
    } else if (status !== 4) throw new HostError('unsupported')
    if (status === 4 || performance.now() >= nextYield) {
      await new Promise<void>((resolve) => setTimeout(resolve, 0))
      nextYield = performance.now() + 8
    }
  }
  wasm.jobs_cancel(handle)
  if (wasm.jobs_next(handle)) throw new HostError('unsupported')
  return receipt(run)
}

function track(run: Run | undefined, options: { active: Set<Job>; commands: Registry }): Job {
  const { active, commands } = options
  let result: Promise<Result> | undefined
  function wait() {
    if (result) return result
    if (!run) throw new HostError('closed')
    result = drive(run, commands).finally(() => {
      active.delete(job)
      run?.wasm.jobs_free(run.handle)
      run = undefined
    })
    return result
  }
  const job = Object.freeze({
    cancel() {
      run?.controller.abort()
      return wait()
    },
    wait,
  })
  active.add(job)
  return job
}

function utilities(wasm: Exports) {
  // Registration reads metadata only. The job's own memory ceiling applies at spawn.
  const handle = wasm.jobs_new(0, 0xffffffff)
  if (!handle) throw new HostError('limit')
  try {
    wasm.jobs_utilities(handle)
    const { text, word } = reader({ controller: new AbortController(), handle, wasm })
    const names: string[] = []
    for (let left = word(); left > 0; left--) names.push(text())
    return names
  } finally {
    wasm.jobs_free(handle)
  }
}

// Registration order comes from jobs_utilities. Check the image before dispatching any job.
const manifest = Object.freeze(
  `awk basename cat column cut dirname echo egrep expand expr false fgrep fmt fold gawk grep head jq
mawk nawk nl paste printf rev rg sed seq sort sponge tac tail tee tr true unexpand uniq wc gtimeout
sleep timeout xargs yes factor numfmt tsort base32 base64 b2sum cksum md5 md5sum sha1sum sha224sum
sha256sum sha384sum sha512sum shasum strings xxd od hexdump dd gzip gunzip zcat cmp comm diff du
find join ls stat tar unzip zip cp date env envsubst mv printenv realpath rm split touch truncate`.split(
    /\s+/,
  ),
)

// Local packages can satisfy synchronous spawn on demand. Browsers must fetch before create returns.
const image = (() => {
  const name = './zembed-jobs.wasm'
  const url = new URL(/* @vite-ignore */ name, import.meta.url)
  const read =
    url.protocol === 'file:'
      ? (globalThis.process?.getBuiltinModule?.('node:fs') as typeof Fs | undefined)?.readFileSync
      : undefined
  let ready: WebAssembly.Module | undefined
  let pending: Promise<WebAssembly.Module> | undefined
  let checked = false

  function instantiate() {
    try {
      ready ??= new WebAssembly.Module(read!(url))
    } catch {
      throw new HostError('unsupported')
    }
    const wasm = new WebAssembly.Instance(ready).exports as unknown as Exports
    if (!checked) {
      const names = utilities(wasm)
      if (names.length !== manifest.length || names.some((name, i) => name !== manifest[i]))
        throw new HostError('mismatch')
      checked = true
    }
    return wasm
  }

  return async () => {
    if (!ready && typeof read !== 'function') {
      pending ??= Wasm.compile(name)
      try {
        ready = await pending
      } finally {
        pending = undefined
      }
    }
    return instantiate
  }
})()

function registrations(commands: Registry, shellIndex: number | undefined) {
  if (shellIndex === undefined) return Object.freeze([...commands.keys()])
  if (!commands.size) return manifest
  const names = [...commands.keys()]
  names.splice(shellIndex, 0, ...manifest)
  if (new Set(names).size !== names.length) throw new HostError('unsupported')
  return Object.freeze(names)
}

/** One scheduler per owner. Close drains outstanding jobs before releasing the instance. */
export async function create(commands: Registry, shellIndex: number | undefined) {
  const names = registrations(commands, shellIndex)
  const instantiate = await image()
  let active: Set<Job> | undefined
  let wasm: Exports | undefined
  let closed = false

  function view(policy: Grants): Commands {
    const { capabilities, limits, net } = policy
    function spawn(input: Options): Job {
      if (closed) throw new HostError('closed')
      if (
        !input ||
        typeof input !== 'object' ||
        Object.keys(input).some((key) => !['args', 'name', 'networkId', 'stdin'].includes(key))
      )
        throw new HostError('unsupported')
      const { args = [], name, networkId, stdin = new Uint8Array() } = input
      if (!name || typeof name !== 'string') throw new HostError('unsupported')
      if (!names.includes(name)) throw new HostError('not-found')
      if (!capabilities.commands?.includes(name)) throw new HostError('denied')
      const enabled = Policy.networkId(networkId) && capabilities.net.methods.length > 0
      if (!enabled && commands.get(name) === 'network') throw new HostError('denied')
      const controller = new AbortController()
      const access = enabled && {
        deadline: performance.now() + 10000,
        id: JSON.stringify([networkId, 'net']),
        net,
      }
      wasm ??= instantiate()
      const handle = wasm.jobs_new(limits.fuel, limits.memoryBytes)
      if (!handle) throw new HostError('limit')
      const run: Run = {
        controller,
        ...(access && { exchange: access }),
        ...(policy.files && { files: policy.files }),
        handle,
        wasm,
      }
      try {
        start(run, { commands, input: { args, name }, policy, stdin })
      } catch (error) {
        run.wasm.jobs_free(handle)
        throw error
      }
      active ??= new Set<Job>()
      return track(run, { active, commands })
    }
    return { exec: async (input) => spawn(input).wait(), spawn }
  }

  async function close() {
    closed = true
    const pending = active && Array.from(active, (job) => job.cancel())
    wasm = undefined
    if (pending) await Promise.all(pending)
  }
  return { close, names, view }
}
