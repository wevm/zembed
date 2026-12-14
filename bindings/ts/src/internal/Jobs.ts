/** Drive bounded jobs through the private scheduler ABI. @module */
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
import { HostError, type Limits } from '../Os.js'
import type { Command } from '../programs/index.js'
import * as Wasm from './Wasm.js'

type Exports = {
  jobs_buffer(handle: number): number
  jobs_cancel(handle: number): void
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
  memory: WebAssembly.Memory
}
type Policy = { limits: Required<Limits>; readTmp: boolean; writeTmp: boolean }
type Registry = ReadonlyMap<string, Command['run']>
type Run = { cancelled: boolean; handle: number; wasm: Exports }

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
    if (!handler) throw new HostError('denied')
    const action = handler(context)
    new Uint8Array(run.wasm.memory.buffer, pointer, 65536).set(state)
    return reply(run, action)
  } catch {
    // Never pass host exceptions or malformed actions to a descendant.
    return reply(run, { type: 'fail' })
  }
}

function start(
  run: Run,
  options: { allowed: readonly string[]; input: Invocation; policy: Policy; stdin: Uint8Array },
) {
  const { allowed, input, policy, stdin } = options
  const { ioBytes, outputBytes, pipeBytes } = policy.limits
  if (
    run.wasm.jobs_limits(
      run.handle,
      pipeBytes,
      outputBytes,
      ioBytes,
      Number(policy.readTmp),
      Number(policy.writeTmp),
    ) !== 0
  )
    throw new HostError('limit')
  const out = writer(run)
  out.word(allowed.length)
  for (const name of allowed) {
    out.word(0)
    out.text(name)
  }
  out.invocation(input)
  out.bytes(stdin)
  const status = run.wasm.jobs_start(run.handle, out.length())
  if (status === 2) throw new HostError('not-found')
  if (status === 3) throw new HostError('limit')
  if (status !== 0) throw new HostError('unsupported')
}

async function drive(run: Run, commands: Registry) {
  const { handle, wasm } = run
  // Let the caller cancel before the first callback, then yield between bounded slices.
  await Promise.resolve()
  let nextYield = performance.now() + 8
  while (!run.cancelled) {
    const status = wasm.jobs_next(handle)
    if (status === 0) return receipt(run)
    if (status === 3) {
      // The kernel handles scratch files. Commands have no workspace grant.
      const { word } = reader(run)
      const slot = word()
      const id = word()
      if (wasm.jobs_complete(handle, slot, id, 3, 0) !== 0) throw new HostError('unsupported')
    } else if (status === 1) {
      const length = poll(run, commands)
      if (run.cancelled) break
      wasm.jobs_reply(handle, length)
    } else if (status !== 4) throw new HostError('unsupported')
    if (performance.now() >= nextYield) {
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
      if (run) run.cancelled = true
      return wait()
    },
    wait,
  })
  active.add(job)
  return job
}

/** One scheduler per owner. Close drains outstanding jobs before releasing the instance. */
export async function create(commands: Registry) {
  const module = await Wasm.compile('./zembed-jobs.wasm')
  const active = new Set<Job>()
  let wasm: Exports | undefined = (await WebAssembly.instantiate(module))
    .exports as unknown as Exports

  function view(allowed: readonly string[], policy: Policy): Commands {
    const { limits } = policy
    function spawn(input: Options): Job {
      if (!wasm) throw new HostError('closed')
      if (
        !input ||
        typeof input !== 'object' ||
        Object.keys(input).some((key) => !['args', 'name', 'stdin'].includes(key))
      )
        throw new HostError('unsupported')
      const { args = [], name, stdin = new Uint8Array() } = input
      if (!name || typeof name !== 'string') throw new HostError('unsupported')
      if (!commands.has(name)) throw new HostError('not-found')
      if (!allowed.includes(name)) throw new HostError('denied')
      const handle = wasm.jobs_new(limits.fuel, limits.memoryBytes)
      if (!handle) throw new HostError('limit')
      const run = { cancelled: false, handle, wasm }
      try {
        start(run, { allowed, input: { args, name }, policy, stdin })
      } catch (error) {
        run.wasm.jobs_free(handle)
        throw error
      }
      return track(run, { active, commands })
    }
    return { exec: async (input) => spawn(input).wait(), spawn }
  }

  async function close() {
    const pending = Array.from(active, (job) => job.cancel())
    wasm = undefined
    await Promise.all(pending)
  }
  return { close, view }
}
