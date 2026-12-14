/** Copy one bounded transition across the src/recovery/bridge.zig ABI. @module */
import { RecoveryError } from '../Errors.js'
import type {
  AdvanceBatch,
  Batch,
  BatchCheckpoint,
  Cell,
  Checkpoint,
  Job,
  PythonFile,
  PythonFileRequest,
  RecordEffect,
  RecordPythonFile,
  Scope,
  Spawn,
  SpawnPythonFiles,
  SpawnScript,
  StoredOptions,
} from '../Recovery.js'
import * as Wasm from './Wasm.js'

const capacity = 50 << 10
const fileKinds = ['read', 'write', 'append'] as const
const filePhases = ['intent', 'accepted'] as const
const fileStatuses = ['ok', 'missing', 'denied', 'uncertain'] as const
const maxBatchSnapshot = 20 << 10
const maxFileBytes = 12 << 10
const maxSnapshot = 16 << 10
const errors = [
  'invalid',
  'not-found',
  'busy',
  'ownership-lost',
  'not-checkpointable',
  'permission-denied',
  'storage',
  'limited',
] as const
const phases = ['intent', 'uncertain', 'recorded'] as const
const prefix = 128
const statuses = ['running', 'exited', 'limited', 'cancelled', 'failed'] as const

type Exports = {
  memory: WebAssembly.Memory
  recovery_buffer(): number
  recovery_run(
    ptr: number,
    op: number,
    head: number,
    input: number,
    fuel: number,
    grants: number,
  ): number
}

function identifier(id: string) {
  if (typeof id !== 'string' || !/^[a-zA-Z0-9_-]{1,64}$/.test(id))
    throw new RecoveryError('invalid')
  return new TextEncoder().encode(id)
}

function validate(policy: Scope) {
  const { fuel, grants } = policy
  if (!Number.isInteger(fuel) || fuel < 1 || fuel > 1000000) throw new RecoveryError('invalid')
  if (!Number.isInteger(grants) || grants < 0 || grants > 31) throw new RecoveryError('invalid')
}

function bounded(bytes: Uint8Array, limit: number) {
  if (!(bytes instanceof Uint8Array) || !bytes.length || bytes.length > limit)
    throw new RecoveryError('invalid')
}

function validateCall(call: number) {
  if (!Number.isInteger(call) || call < 1 || call > 0xffffffff) throw new RecoveryError('invalid')
}

function payload(call: number, size: number) {
  validateCall(call)
  const input = new Uint8Array(size)
  new DataView(input.buffer).setUint32(0, call, true)
  return input
}

function validateBinding(binding: Uint8Array) {
  if (!(binding instanceof Uint8Array) || binding.length !== 32) throw new RecoveryError('invalid')
}

function encodeText(text: string) {
  if (typeof text !== 'string' || text.length > 4096 || !text.isWellFormed())
    throw new RecoveryError('invalid')
  const bytes = new TextEncoder().encode(text)
  bounded(bytes, 4096)
  return bytes
}

/** Freeze the approved request before the ownership check can yield. */
export function acceptPythonFile(options: PythonFileRequest) {
  const { binding, call, data, id, kind, path } = options
  const allowed = ['binding', 'call', 'data', 'id', 'kind', 'path']
  if (Object.keys(options).some((key) => !allowed.includes(key)))
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  validateBinding(binding)
  validateCall(call)
  const tag = fileKinds.indexOf(kind)
  const name = encodeText(path)
  if (tag < 0 || !(data instanceof Uint8Array) || name.length + data.length > maxFileBytes)
    throw new RecoveryError('invalid')

  const input = new Uint8Array(41 + name.length + data.length)
  const view = new DataView(input.buffer)
  input.set(binding)
  view.setUint32(32, call, true)
  input[36] = tag
  view.setUint32(37, name.length, true)
  input.set(name, 41)
  input.set(data, 41 + name.length)
  return { input, job: id, op: 25 }
}

/** Pair the next receipt with its post-delivery snapshot. */
export function advance(options: AdvanceBatch) {
  const { call, id, snapshot } = options
  if (Object.keys(options).some((key) => !['call', 'id', 'snapshot'].includes(key)))
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  bounded(snapshot, maxBatchSnapshot)
  const input = payload(call, 4 + snapshot.length)
  input.set(snapshot, 4)
  return { input, job: id, op: 21 }
}

/** Capture the original call order and JSON bytes before admission or the acceptance fence. */
export function batch(options: BatchCheckpoint, op: 18 | 19) {
  const { calls, id, snapshot } = options
  if (Object.keys(options).some((key) => !['calls', 'id', 'snapshot'].includes(key)))
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  bounded(snapshot, maxBatchSnapshot)
  if (!Array.isArray(calls) || calls.length < 2 || calls.length > 8)
    throw new RecoveryError('invalid')

  const count = calls.length
  const bytes = new Uint8Array(16 + count * (72 + 256) + snapshot.length)
  const seen = new Set<number>()
  const view = new DataView(bytes.buffer)
  view.setUint32(0, count, true)
  view.setUint32(12, snapshot.length, true)
  let offset = 16
  for (let i = 0; i < count; i++) {
    const entry = calls[i]
    if (!entry || typeof entry !== 'object') throw new RecoveryError('invalid')
    if (Object.keys(entry).some((key) => !['arguments', 'call', 'tool'].includes(key)))
      throw new RecoveryError('not-checkpointable')
    const { arguments: args, call, tool } = entry
    validateCall(call)
    if (seen.has(call)) throw new RecoveryError('invalid')
    seen.add(call)
    bounded(args, 256)
    view.setUint32(offset, call, true)
    bytes.set(identifier(tool), offset + 4)
    view.setUint32(offset + 68, args.length, true)
    bytes.set(args, offset + 72)
    offset += 72 + args.length
  }
  bytes.set(snapshot, offset)
  return { input: bytes.subarray(0, offset + snapshot.length), job: id, op }
}

/** Capture every byte before the store fence or a lazy image load can yield. */
export function checkpoint(options: Checkpoint) {
  const { arguments: args, call, id, snapshot, tool } = options
  if (
    Object.keys(options).some(
      (key) => !['arguments', 'call', 'id', 'snapshot', 'tool'].includes(key),
    )
  )
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  bounded(snapshot, maxSnapshot)
  bounded(args, 256)
  const input = payload(call, 72 + snapshot.length + args.length)
  input.set(identifier(tool), 4)
  new DataView(input.buffer).setUint32(68, snapshot.length, true)
  input.set(snapshot, 72)
  input.set(args, 72 + snapshot.length)
  return { input, job: id, op: 14 }
}

function decodeBatch(bytes: Uint8Array): Batch {
  const phase = phases[bytes[0] ?? -1]
  if (!phase || bytes.length < 21) throw new RecoveryError('invalid')
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length)
  const fuel = view.getUint32(1, true)
  const count = view.getUint32(5, true)
  const cursor = view.getUint32(9, true)
  const received = view.getUint32(13, true)
  const size = view.getUint32(17, true)
  if (count < 2 || count > 8 || received > count || cursor > received)
    throw new RecoveryError('invalid')
  if ((phase === 'recorded') !== (received === count) || (phase === 'intent' && received))
    throw new RecoveryError('invalid')
  if (cursor && phase !== 'recorded') throw new RecoveryError('invalid')

  let offset = 21
  function take(length: number) {
    if (offset + length > bytes.length) throw new RecoveryError('invalid')
    const value = bytes.subarray(offset, offset + length)
    offset += length
    return value
  }

  const calls = []
  const pending = new Set<number>()
  for (let i = 0; i < count; i++) {
    const start = offset
    const header = take(72)
    const call = view.getUint32(start, true)
    const tool = new TextDecoder().decode(header.subarray(4, 68)).replace(/\0+$/, '')
    const args = take(view.getUint32(start + 68, true))
    if (!call || pending.has(call)) throw new RecoveryError('invalid')
    pending.add(call)
    identifier(tool)
    bounded(args, 256)
    calls.push({ arguments: args, call, tool })
  }
  const snapshot = take(size)
  bounded(snapshot, maxBatchSnapshot)

  const replies = []
  for (let i = 0; i < received; i++) {
    const start = offset
    take(8)
    const call = view.getUint32(start, true)
    const reply = take(view.getUint32(start + 4, true))
    if (!pending.delete(call)) throw new RecoveryError('invalid')
    bounded(reply, 512)
    replies.push({ call, reply })
  }
  if (offset !== bytes.length) throw new RecoveryError('invalid')
  return { calls, cursor, fuel, phase, replies, snapshot }
}

function decodeCell(bytes: Uint8Array): Cell {
  const phase = phases[bytes[0] ?? -1]
  if (!phase || bytes.length < 81) throw new RecoveryError('invalid')
  const view = new DataView(bytes.buffer, bytes.byteOffset)
  const fuel = view.getUint32(1, true)
  const call = view.getUint32(5, true)
  const tool = new TextDecoder().decode(bytes.subarray(9, 73)).replace(/\0+$/, '')
  const end = 81 + view.getUint32(73, true)
  const offset = end + view.getUint32(77, true)
  if (!call || offset > bytes.length) throw new RecoveryError('invalid')
  identifier(tool)
  const snapshot = bytes.subarray(81, end)
  const args = bytes.subarray(end, offset)
  const reply = bytes.subarray(offset)
  bounded(snapshot, maxSnapshot)
  bounded(args, 256)
  if (phase === 'recorded') bounded(reply, 512)
  else if (reply.length) throw new RecoveryError('invalid')
  return { arguments: args, call, fuel, phase, reply, snapshot, tool }
}

function decodePythonFile(bytes: Uint8Array): PythonFile | null {
  if (!bytes.length) return null
  const phase = filePhases[bytes[0] ?? -1]
  const kind = fileKinds[bytes[37] ?? -1]
  if (!phase || !kind || bytes.length < 42) throw new RecoveryError('invalid')

  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.length)
  const binding = bytes.subarray(1, 33)
  const call = view.getUint32(33, true)
  const end = 42 + view.getUint32(38, true)
  validateBinding(binding)
  validateCall(call)
  if (end > bytes.length || bytes.length > 42 + maxFileBytes || !binding.some(Boolean))
    throw new RecoveryError('invalid')
  const name = bytes.subarray(42, end)
  bounded(name, 4096)
  // A leading byte order mark belongs to the guest path.
  try {
    const path = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true }).decode(name)
    return { binding, call, data: bytes.subarray(end), kind, path, phase }
  } catch (cause) {
    throw new RecoveryError('invalid', { cause })
  }
}

type Transition = {
  input?: Uint8Array
  job?: string
  op: number
  policy?: Scope
}

async function reactor(module: WebAssembly.Module) {
  const instance = await WebAssembly.instantiate(module, {})
  const wasm = instance.exports as unknown as Exports
  return { module, ptr: wasm.recovery_buffer() >>> 0, wasm }
}

/** Pin the machine identity. No imports grant access to ambient capabilities. */
export async function load(options: StoredOptions) {
  const { fuel = 100000, grants = 0, id = 'default' } = options
  const machine = identifier(id)
  const initial = { fuel, grants }
  validate(initial)

  let image = await reactor(options.module ?? (await Wasm.compile('./zembed-recovery.wasm')))

  function propose(head: Uint8Array, options: Transition) {
    const { ptr, wasm } = image
    const { input, job, op, policy = initial } = options
    if (policy !== initial) validate(policy)
    const size = input?.length ?? 0
    if (head.length > capacity - prefix) throw new RecoveryError('storage')
    if ((op < 14 && size > 4096) || head.length + size > capacity - prefix)
      throw new RecoveryError('invalid')
    const bytes = new Uint8Array(wasm.memory.buffer, ptr, capacity)
    bytes.fill(0, 0, prefix)
    bytes.set(machine)
    if (job !== undefined) bytes.set(identifier(job), 64)
    bytes.set(head, prefix)
    if (input) bytes.set(input, prefix + head.length)

    const status = wasm.recovery_run(ptr, op, head.length, size, policy.fuel, policy.grants)
    if (status === 9) return './zembed-recovery-programs.wasm'
    if (status === 10) return './zembed-recovery-cell.wasm'
    if (status !== 0) throw new RecoveryError(errors[status - 1] ?? 'invalid')
    const length = new DataView(wasm.memory.buffer, ptr).getUint32(0, true)
    if ((!length && op !== 24) || length > capacity - prefix) throw new RecoveryError('invalid')
    return new Uint8Array(wasm.memory.buffer, ptr + 4, length).slice()
  }

  function run(head: Uint8Array, options: Transition) {
    const next = propose(head, options)
    if (typeof next === 'string') throw new RecoveryError('not-checkpointable')
    return next
  }

  // Only admission and claim can request another decoder. No step or store write runs twice.
  async function admit(head: Uint8Array, options: Transition) {
    const next = propose(head, options)
    if (typeof next !== 'string') return next
    const saved = new Uint8Array(head)
    const request = options.input ? { ...options, input: new Uint8Array(options.input) } : options
    image = await reactor(await Wasm.compile(next))
    return run(saved, request)
  }

  function cell(head: Uint8Array, job: string) {
    return decodeCell(run(head, { job, op: 17 }))
  }

  return {
    accept(head: Uint8Array, request: ReturnType<typeof checkpoint>) {
      const { input, job } = request
      const stored = (() => {
        try {
          return cell(head, job)
        } catch (error) {
          if (error instanceof RecoveryError && error.code === 'not-found')
            throw new RecoveryError('permission-denied')
          throw error
        }
      })()
      const { arguments: args, call, snapshot, tool } = stored
      const expected = checkpoint({ arguments: args, call, id: job, snapshot, tool }).input
      if (input.length !== expected.length || input.some((byte, i) => byte !== expected[i]))
        throw new RecoveryError('permission-denied')
      return run(head, { input: input.subarray(0, 68), job, op: 15 })
    },
    admit,
    batch(head: Uint8Array, job: string) {
      return decodeBatch(run(head, { job, op: 22 }))
    },
    cell,
    fuel,
    id,
    inspect(head: Uint8Array, id: string): Job {
      const bytes = run(head, { job: id, op: 6 })
      const status = statuses[bytes[0] ?? -1]
      if (!status || bytes.length < 5) throw new RecoveryError('invalid')
      const fuel = new DataView(bytes.buffer).getUint32(1, true)
      return { fuel, status, stdout: bytes.subarray(5) }
    },
    get module() {
      return image.module
    },
    pythonFile(head: Uint8Array, job: string) {
      return decodePythonFile(run(head, { job, op: 24 }))
    },
    run,
    spawn(head: Uint8Array, options: Spawn) {
      const { id, name, stdin } = options
      if (Object.keys(options).some((key) => !['id', 'name', 'stdin'].includes(key)))
        throw new RecoveryError('not-checkpointable')
      if (name !== 'cat' && name !== 'pipe') throw new RecoveryError('not-checkpointable')
      if (!(stdin instanceof Uint8Array)) throw new RecoveryError('invalid')
      return run(head, { input: stdin, job: id, op: name === 'cat' ? 1 : 9 })
    },
    spawnScript(head: Uint8Array, options: SpawnScript) {
      const { id, name, source } = options
      if (Object.keys(options).some((key) => !['id', 'name', 'source'].includes(key)))
        throw new RecoveryError('not-checkpointable')
      if (name !== 'python' && name !== 'sh') throw new RecoveryError('not-checkpointable')
      if (!(source instanceof Uint8Array)) throw new RecoveryError('invalid')
      return admit(head, { input: source, job: id, op: name === 'python' ? 12 : 13 })
    },
  }
}

/** Record opaque result bytes for one effect or a single call in a batch. */
export function record(options: RecordEffect, op: 16 | 20) {
  const { call, id, reply } = options
  if (Object.keys(options).some((key) => !['call', 'id', 'reply'].includes(key)))
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  bounded(reply, 512)
  const input = payload(call, 4 + reply.length)
  input.set(reply, 4)
  return { input, job: id, op }
}

/** The program image checks the reply against the accepted operation. */
export function recordPythonFile(options: RecordPythonFile) {
  const { binding, call, data, id, status } = options
  const allowed = ['binding', 'call', 'data', 'id', 'status']
  if (Object.keys(options).some((key) => !allowed.includes(key)))
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  validateBinding(binding)
  validateCall(call)
  const tag = fileStatuses.indexOf(status)
  if (tag < 0 || !(data instanceof Uint8Array) || data.length > 4096)
    throw new RecoveryError('invalid')

  const input = new Uint8Array(37 + data.length)
  input.set(binding)
  new DataView(input.buffer).setUint32(32, call, true)
  input[36] = tag
  input.set(data, 37)
  return { input, job: id, op: 26 }
}

/** Capture the invocation before loading the optional program image. */
export function spawnPythonFiles(options: SpawnPythonFiles) {
  const { binding, id, read, source, write } = options
  const allowed = ['binding', 'id', 'read', 'source', 'write']
  if (Object.keys(options).some((key) => !allowed.includes(key)))
    throw new RecoveryError('not-checkpointable')
  identifier(id)
  validateBinding(binding)
  if (!binding.some(Boolean) || typeof read !== 'boolean' || typeof write !== 'boolean')
    throw new RecoveryError('invalid')

  const text = encodeText(source)
  const input = new Uint8Array(33 + text.length)
  input.set(binding)
  input[32] = Number(read) | (Number(write) << 1)
  input.set(text, 33)
  return { input, job: id, op: 23 }
}
