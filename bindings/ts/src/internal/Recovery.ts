/** Copy one bounded transition across the src/recovery/bridge.zig ABI. @module */
import { RecoveryError } from '../Errors.js'
import type { Job, Spawn, StoredOptions } from '../Recovery.js'
import * as Wasm from './Wasm.js'

const capacity = 16 << 10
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
const statuses = ['running', 'exited', 'limited', 'cancelled'] as const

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

/** Pin policy once per owner. No imports grant access to ambient capabilities. */
export async function load(options: StoredOptions) {
  const { fuel = 100000, grants = 0, id = 'default' } = options
  const machine = identifier(id)
  if (!Number.isInteger(fuel) || fuel < 1 || fuel > 1000000) throw new RecoveryError('invalid')
  if (!Number.isInteger(grants) || grants < 0 || grants > 3) throw new RecoveryError('invalid')

  const module = options.module ?? (await Wasm.compile('./zembed-recovery.wasm'))
  const instance = await WebAssembly.instantiate(module, {})
  const wasm = instance.exports as unknown as Exports
  const ptr = wasm.recovery_buffer() >>> 0

  function run(op: number, head: Uint8Array, job?: string, stdin?: Uint8Array) {
    const input = stdin?.length ?? 0
    if (128 + head.length + input > capacity) throw new RecoveryError('invalid')
    const bytes = new Uint8Array(wasm.memory.buffer, ptr, capacity)
    bytes.fill(0, 0, 128)
    bytes.set(machine)
    if (job !== undefined) bytes.set(identifier(job), 64)
    bytes.set(head, 128)
    if (stdin) bytes.set(stdin, 128 + head.length)

    const status = wasm.recovery_run(ptr, op, head.length, input, fuel, grants)
    if (status !== 0) throw new RecoveryError(errors[status - 1] ?? 'invalid')
    const length = new DataView(wasm.memory.buffer, ptr).getUint32(0, true)
    if (length === 0 || length > capacity - 4) throw new RecoveryError('invalid')
    return new Uint8Array(wasm.memory.buffer, ptr + 4, length).slice()
  }

  return {
    fuel,
    inspect(head: Uint8Array, id: string): Job {
      const bytes = run(6, head, id)
      const status = statuses[bytes[0] ?? -1]
      if (!status || bytes.length < 5) throw new RecoveryError('invalid')
      const fuel = new DataView(bytes.buffer).getUint32(1, true)
      return { fuel, status, stdout: bytes.subarray(5) }
    },
    run,
    spawn(head: Uint8Array, options: Spawn) {
      const { id, name, stdin } = options
      if (Object.keys(options).some((key) => !['id', 'name', 'stdin'].includes(key)))
        throw new RecoveryError('not-checkpointable')
      if (name !== 'cat' && name !== 'pipe') throw new RecoveryError('not-checkpointable')
      if (!(stdin instanceof Uint8Array) || stdin.length > 4096) throw new RecoveryError('invalid')
      return run(name === 'cat' ? 1 : 9, head, id, stdin)
    },
  }
}
