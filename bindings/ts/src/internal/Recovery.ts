/** Copy one bounded transition across the src/recovery/bridge.zig ABI. @module */
import { RecoveryError } from '../Errors.js'
import type {
  Cell,
  Checkpoint,
  Job,
  RecordEffect,
  Scope,
  Spawn,
  SpawnScript,
  StoredOptions,
} from '../Recovery.js'
import * as Wasm from './Wasm.js'

const capacity = 18 << 10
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

function payload(call: number, size: number) {
  if (!Number.isInteger(call) || call < 1 || call > 0xffffffff) throw new RecoveryError('invalid')
  const input = new Uint8Array(size)
  new DataView(input.buffer).setUint32(0, call, true)
  return input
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
    if ((op !== 14 && size > 4096) || head.length + size > capacity - prefix)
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
    if (length === 0 || length > capacity - prefix) throw new RecoveryError('invalid')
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
    record(head: Uint8Array, options: RecordEffect) {
      const { call, id, reply } = options
      if (Object.keys(options).some((key) => !['call', 'id', 'reply'].includes(key)))
        throw new RecoveryError('not-checkpointable')
      bounded(reply, 512)
      const input = payload(call, 4 + reply.length)
      input.set(reply, 4)
      return run(head, { input, job: id, op: 16 })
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
