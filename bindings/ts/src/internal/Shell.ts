/** Decode shell replies and drive a portable checkpoint through a scoped mount. @module */
import * as Mount from '../Mount.js'
import { HostError } from '../Os.js'
import type { Advance, Result } from '../Shell.js'
import * as Wasm from './Wasm.js'

const capacity = 5 << 20
const errors = ['invalid', 'denied', 'limit', 'unsupported', 'syntax'] as const

type Exports = {
  memory: WebAssembly.Memory
  zsh_alloc(size: number): number
  zsh_free(ptr: number, size: number): void
  zsh_step(input: number, length: number, output: number, capacity: number): number
}

type Policy = {
  binding: Mount.Binding
  claim(): Promise<Mount.Session>
  cwd: string
  fuel: number
  grants: Mount.Grants
  image(): Promise<Exports>
  memory: number
  pipeBytes: number
  programs: readonly string[]
  read: string
  write: string
}

/** One lazy checkpoint image per machine. Only synchronous steps borrow its memory. */
export async function open() {
  const instance = await WebAssembly.instantiate(
    await Wasm.compile('./zembed-shell-checkpoint.wasm'),
  )
  return instance.exports as unknown as Exports
}

/** Copy a JSON byte stream out of either shell image. */
export function stream(data: unknown) {
  if (!Array.isArray(data) || !data.every((n) => Number.isInteger(n) && n >= 0 && n <= 255))
    throw new HostError('unsupported')
  return new Uint8Array(data)
}

/** Both shell images return independent terminal streams. */
export function result(reply: unknown): Result {
  if (
    !reply ||
    typeof reply !== 'object' ||
    !('exitCode' in reply) ||
    typeof reply.exitCode !== 'number' ||
    !Number.isInteger(reply.exitCode) ||
    !('stderr' in reply) ||
    !('stdout' in reply)
  )
    throw new HostError('unsupported')
  return { exitCode: reply.exitCode, stderr: stream(reply.stderr), stdout: stream(reply.stdout) }
}

function request(value: unknown): Mount.Request {
  if (!value || typeof value !== 'object' || !('bytes' in value)) throw new HostError('invalid')
  // The mount session validates all fields, including the revision for a replacement.
  return { ...value, bytes: stream(value.bytes) } as Mount.Request
}

function step(wasm: Exports, input: { head: Uint8Array; message: object }) {
  const json = new TextEncoder().encode(JSON.stringify(input.message))
  const length = 4 + json.length + input.head.length
  if (length > 6 << 20) throw new HostError('limit')
  const ptr = wasm.zsh_alloc(length) >>> 0
  if (!ptr) throw new HostError('limit')
  const output = wasm.zsh_alloc(capacity) >>> 0
  try {
    if (!output) throw new HostError('limit')
    const frame = new Uint8Array(wasm.memory.buffer, ptr, length)
    new DataView(frame.buffer).setUint32(ptr, json.length, true)
    frame.set(json, 4)
    frame.set(input.head, 4 + json.length)

    const count = wasm.zsh_step(ptr, length, output, capacity)
    if (count < 4 || count > capacity) throw new HostError(errors[-count - 1] ?? 'invalid')
    const buffer = wasm.memory.buffer
    const n = new DataView(buffer).getUint32(output, true)
    if (n > count - 4) throw new HostError('invalid')
    const data = new Uint8Array(buffer, output + 4, n)
    const reply: unknown = JSON.parse(new TextDecoder().decode(data))
    if (!reply || typeof reply !== 'object') throw new HostError('invalid')
    const head = new Uint8Array(buffer, output + 4 + n, count - 4 - n).slice()
    return { head, reply }
  } finally {
    if (output) wasm.zsh_free(output, capacity)
    wasm.zsh_free(ptr, length)
  }
}

/** Only an effect in the loaded head authorizes a worker call. Never retry a failed publish. */
export async function advance(options: Advance, policy: Policy): Promise<Result | undefined> {
  const { job, source, store } = options
  const { binding, claim, grants, image, ...scope } = policy
  const message = {
    job,
    source,
    ...scope,
    ...binding,
    rights: grants.write ? 3 : 1,
    maxBytes: grants.maxBytes,
  }
  const row = await store.load(job)
  if (
    row !== null &&
    (!(row?.head instanceof Uint8Array) ||
      !row.head.length ||
      typeof row.token !== 'string' ||
      !row.token)
  )
    throw new HostError('invalid')
  if (row && row.head.byteLength > capacity) throw new HostError('limit')
  const head = row ? new Uint8Array(row.head) : new Uint8Array()
  const expected = row?.token ?? null
  const wasm = await image()
  let next = step(wasm, { head, message })
  if ('effect' in next.reply) {
    if (!row) throw new HostError('invalid')
    const effect = request(next.reply.effect)
    const session = await claim()
    const lookup = 'lookup' in next.reply && next.reply.lookup === true
    const receipt = await session.execute(effect).catch((error: unknown) => {
      if (lookup && error instanceof Mount.MountError && error.code === 'not-found') return null
      throw error
    })
    const outcome = receipt
      ? { reply: Array.from(receipt.bytes), revision: receipt.revision }
      : { missing: true }
    next = step(wasm, { head, message: { ...message, ...outcome } })
    if ('effect' in next.reply) throw new HostError('invalid')
  }

  const receipt = 'result' in next.reply ? result(next.reply.result) : undefined
  if (!next.head.length) {
    if (!receipt || !row) throw new HostError('invalid')
    return receipt
  }
  const exchange = await store.compareExchange({ expected, head: next.head, id: job })
  if (exchange.status === 'uncertain') throw new HostError('uncertain')
  if (
    exchange.status !== 'stored' ||
    typeof exchange.token !== 'string' ||
    !exchange.token ||
    exchange.token === expected
  )
    throw new HostError('conflict')
  return receipt
}
