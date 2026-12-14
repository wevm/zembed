/** Fence live effects with a worker claim and check each delivery. @module */
import { MountError, type Options, type Reply, type Request, type Session } from '../Mount.js'
import * as Wasm from './Wasm.js'

const listLimit = 65536
const operations = { read: 0, append: 1, replace: 2, create: 3, remove: 4, list: 5 }
const pathLimit = 4096

type Exports = {
  memory: WebAssembly.Memory
  zfs_mount_check(...args: number[]): number
  zfs_mount_input(): number
  zfs_mount_reply(op: number, ptr: number, len: number): number
}

/** Encode the mount rights for both the shell and the worker guard. */
export function rights(grants: Options['grants']) {
  if (!grants.read) return 0
  return 1 | (grants.write ? 2 : 0) | (grants.remove ? 4 : 0) | (grants.list ? 8 : 0)
}

/** One static input slab per machine, shared by all of its scoped sessions. */
export async function create() {
  const encoder = new TextEncoder()
  const instance = await WebAssembly.instantiate(await Wasm.compile('./zembed-mount.wasm'))
  let wasm: Exports | undefined = instance.exports as unknown as Exports
  const ptr = wasm.zfs_mount_input() >>> 0
  return {
    check(grants: Options['grants'], request: Omit<Request, 'id'>) {
      if (!wasm) throw new MountError('closed')
      const path = encoder.encode(request.path)
      if (path.length > pathLimit) throw new MountError('limit')
      new Uint8Array(wasm.memory.buffer, ptr, pathLimit).set(path)
      const status = wasm.zfs_mount_check(
        ptr,
        path.length,
        operations[request.op],
        rights(grants),
        request.bytes.length,
        grants.maxBytes,
        request.expectedRevision ?? 0,
      )
      if (status !== 0)
        throw new MountError((['denied', 'invalid', 'limit'] as const)[status - 1] ?? 'unsupported')
    },
    checkReply(op: Request['op'], bytes: Uint8Array) {
      if (!wasm) throw new MountError('closed')
      new Uint8Array(wasm.memory.buffer, ptr, bytes.length).set(bytes)
      const status = wasm.zfs_mount_reply(operations[op], ptr, bytes.length)
      if (status !== 0) throw new MountError(status === 3 ? 'limit' : 'invalid')
    },
    close() {
      wasm = undefined
    },
  }
}

function positive(value: number) {
  if (!Number.isInteger(value) || value <= 0 || value > 0xffffffff) throw new MountError('invalid')
  return value
}

function copy(bytes: Uint8Array, limit: number) {
  if (!(bytes instanceof Uint8Array)) throw new MountError('invalid')
  if (Reflect.get(Uint8Array.prototype, 'byteLength', bytes) > limit) throw new MountError('limit')
  return new Uint8Array(bytes)
}

function snapshot(input: Request, limit: number): Request {
  if (
    !input ||
    Object.keys(input).some((k) => !['bytes', 'id', 'op', 'path', 'expectedRevision'].includes(k))
  )
    throw new MountError('unsupported')
  const { bytes, expectedRevision, id, op, path } = input
  if (
    typeof id !== 'string' ||
    !id ||
    !id.isWellFormed() ||
    typeof path !== 'string' ||
    !path.isWellFormed()
  )
    throw new MountError('invalid')
  if (path.length > pathLimit) throw new MountError('limit')
  if (typeof op !== 'string' || !Object.hasOwn(operations, op)) throw new MountError('unsupported')
  const value = { bytes: copy(bytes, limit), id, path }
  if (op === 'remove' || op === 'replace')
    return { ...value, expectedRevision: positive(expectedRevision), op }
  if (expectedRevision !== undefined) throw new MountError('invalid')
  return { ...value, op }
}

/** Keep the epoch private. A stale session must never silently claim again. */
export async function claim(options: Options, host: claim.Host): Promise<Session> {
  const { binding, grants, worker } = options
  async function verify() {
    if (host.signal.aborted) throw new MountError('closed')
    if (!grants.read) throw new MountError('denied')
    const current = await worker.binding()
    if (
      !current ||
      current.incarnation !== binding.incarnation ||
      current.provider !== binding.provider ||
      current.tenant !== binding.tenant ||
      current.workspace !== binding.workspace
    )
      throw new MountError('denied')
    if (host.signal.aborted) throw new MountError('closed')
  }

  await verify()
  const epoch = positive(await worker.claim(binding, grants))
  await verify()

  async function execute(request: Request): Promise<Reply> {
    await verify()
    host.check(grants, request)
    if (request.op === 'create' && worker.supportsCreate !== true)
      throw new MountError('unsupported')
    const { op } = request
    const bounded = op === 'list' || op === 'remove'
    const reply = await worker.execute(epoch, request)
    if (!reply) throw new MountError('invalid')
    const bytes = copy(
      reply.bytes,
      bounded ? Math.min(grants.maxBytes, listLimit) : grants.maxBytes,
    )
    if (bounded) host.checkReply(op, bytes)
    const revision = positive(reply.revision)
    await verify()
    return { bytes, revision }
  }

  return {
    async bulk(requests) {
      if (!Array.isArray(requests)) throw new MountError('invalid')
      // Freeze the reachable prefix before the first await, but deliver failures in order.
      const inputs: Request[] = []
      const replies: Reply[] = []
      try {
        for (const request of requests) inputs.push(snapshot(request, grants.maxBytes))
      } catch (error) {
        for (const request of inputs) await execute(request)
        throw error
      }
      for (const request of inputs) replies.push(await execute(request))
      return replies
    },
    async execute(request) {
      return execute(snapshot(request, grants.maxBytes))
    },
  }
}

declare namespace claim {
  type Host = {
    check(grants: Options['grants'], request: Omit<Request, 'id'>): void
    checkReply(op: Request['op'], bytes: Uint8Array): void
    signal: AbortSignal
  }
}
