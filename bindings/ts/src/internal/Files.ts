/** Translate SDK calls to the private volume ABI. One synchronous call owns the slab. @module */
import type { Json } from '../Cell.js'
import type { FileRequest } from './Policy.js'
import type {
  Backend,
  Bytes,
  Commit,
  Committed,
  File,
  Files,
  Permissions,
  Stats,
} from '../Files.js'
import { HostError } from '../Sandbox.js'
import type { Store } from '../Sandbox.js'
import type * as Shell from '../Shell.js'
import * as Abi from './Abi.js'
import type * as Stored from './Stored.js'
import * as Wasm from './Wasm.js'

const encoder = new TextEncoder()
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })
const max = 0xffffffff
const errors: Readonly<Record<number, HostError['code']>> = Abi.fileErrors

type Exports = {
  memory: WebAssembly.Memory
  zfs_backend(handle: number, length: number): number
  zfs_sink_reserve(sink: number, length: number): number
  zfs_call(...args: number[]): number
  zfs_close(handle: number): void
  zfs_input(handle: number, size: number): number
  zfs_open(): number
  /** Present only in zembed-sh.wasm. */
  zsh_exec?(...args: number[]): number
}
type Access = { cwd: Uint8Array; read: Uint8Array; write: Uint8Array; revoked?: AbortSignal }
type Request = {
  access: Access
  op: number
  path: Bytes
  a?: Bytes
  b?: Bytes
  file?: File
  whole?: boolean
  retry?: { sequence: number; stream: string } | undefined
  start?: number
  end?: number
  /** Milliseconds that replace the sandbox's clock, as Node `fs` in a cell sends them. */
  time?: number | undefined
}
type Machine = {
  binding: string
  /** The sandbox's wall clock in milliseconds. Without one, file times read the host's. */
  clock?: (() => number) | undefined
  handle: number
  input?: Input | undefined
  name?: Uint8Array | undefined
  reply?: Uint32Array | undefined
  stored?: Stored.Driver
  upload?: Uint8Array | undefined
  wasm: Exports | undefined
}
type Input = {
  access: Access
  end: number
  path: string | undefined
  pathAt: number
  readAt: number
  slab: Uint8Array
  writeAt: number
}
type Options = { cwd?: string; permissions?: Permissions }

/** One restricted view of the sandbox's shared volume. */
export type View = {
  cwd: string
  permissions: Readonly<Required<Omit<Permissions, 'env' | 'net'>>>
  fs: Files
  during(signal: AbortSignal): Files
  provider(request: FileRequest): Json
  scope(options: Options, revoked: AbortSignal): View
  /** Run a shell script on this view's files. Only the shell image serves it. */
  script(options: Script): Shell.Result
}
type Script = {
  /** Without file access the script names no file. */
  files: boolean
  fuel: number
  memoryBytes: number
  source: string
}

function text(input: string) {
  if (typeof input !== 'string' || !input.isWellFormed()) throw new HostError('invalid-text')
  return input
}

function bytes(input: Bytes) {
  if (input instanceof Uint8Array) return input
  if (text(input).length > 16 << 20) throw new HostError('limit')
  return encoder.encode(input)
}

// Small strings encode directly into the reusable Wasm slab. Keep large strings exact
// rather than permanently reserving three bytes per UTF-16 code unit.
function payload(input: Bytes) {
  if (typeof input === 'string' && input.length <= 4096) return text(input)
  const data = bytes(input)
  if (lengthOf(data) > 16 << 20) throw new HostError('limit')
  return data
}

// Read the typed array's actual length. A caller's getter must not run after admission.
const arrayLength = Object.getOwnPropertyDescriptor(
  Object.getPrototypeOf(Uint8Array.prototype),
  'length',
)!.get!

function lengthOf(input: Bytes): number {
  return typeof input === 'string' ? input.length : arrayLength.call(input)
}

function capacity(input: Bytes) {
  return typeof input === 'string' ? input.length * 3 : lengthOf(input)
}

function index(value: number) {
  if (!Number.isInteger(value) || value < 0 || value > max) throw new HostError('invalid-range')
  return value
}

function roots(paths: readonly string[] = []) {
  if (!Array.isArray(paths)) throw new HostError('unsupported')
  let joined = ''
  for (const path of paths) {
    if (!text(path) || path.includes('\0')) throw new HostError('invalid-path')
    if (joined.length + path.length > 8192) throw new HostError('limit')
    joined += (joined ? '\0' : '') + path
  }
  return encoder.encode(joined)
}

function revisionOf(machine: Machine, version: string) {
  if (typeof version !== 'string') return 0
  const revision = Number(version.slice(machine.binding.length))
  if (!Number.isInteger(revision) || revision <= 0 || revision > max) return 0
  return version === machine.binding + revision ? revision : 0
}

// Use a fixed, plain view. The Wasm import must never invoke a caller's getters,
// subarray method or species constructor while the volume is between revisions.
function borrow(data: Uint8Array) {
  const prototype = Uint8Array.prototype
  return new Uint8Array(
    Reflect.get(prototype, 'buffer', data),
    Reflect.get(prototype, 'byteOffset', data),
    Reflect.get(prototype, 'byteLength', data),
  )
}

function wall(machine: Machine) {
  if (!machine.clock) return Date.now()
  try {
    return machine.clock()
  } catch {
    return 0
  }
}

function call(machine: Machine, request: Request) {
  const { access, file } = request
  const { cwd, read, write } = access
  // Read the clock before the slab holds this request, since a host clock may call back in.
  // A scope stamps nothing, so creation draws no clock reading. A throwing clock reads zero.
  const now = request.op === Abi.fileOps.scope ? undefined : (request.time ?? wall(machine))
  const path =
    typeof request.path === 'string' && request.path === machine.input?.path
      ? request.path
      : payload(request.path)
  if (lengthOf(path) > 4096) throw new HostError('limit')
  const a = 'a' in request ? payload(request.a) : ''
  const b = 'b' in request ? payload(request.b) : ''
  const start = file ? index(file.startByte) : (request.start ?? 0)
  const end = file ? index(file.endByte) : (request.end ?? max)
  const whole = file ? file.whole : (request.whole ?? false)
  if (typeof whole !== 'boolean') throw new HostError('invalid-range')
  const expected = file ? revisionOf(machine, file.version) : 0
  const retry = request.retry
  if (
    retry !== undefined &&
    (!retry ||
      !machine.stored ||
      typeof retry.stream !== 'string' ||
      retry.stream.length > 255 ||
      !Number.isInteger(retry.sequence) ||
      retry.sequence < 1 ||
      retry.sequence > max)
  )
    throw new HostError('unsupported')
  const stream = retry && encoder.encode(text(retry.stream))
  const upload =
    typeof a !== 'string' &&
    lengthOf(a) >= 32 << 10 &&
    (request.op === Abi.fileOps.put ||
      request.op === Abi.fileOps.overwrite ||
      request.op === Abi.fileOps.seed ||
      request.op === Abi.fileOps.upsert)
      ? borrow(a)
      : undefined
  const { handle, wasm } = machine
  // Stored operations may have waited for ownership since the caller queued them.
  if (!wasm || access.revoked?.aborted) throw new HostError('closed')
  const size = (upload ? 0 : capacity(a)) + capacity(b) + (stream?.length ?? 0)
  const input = prepare(machine, { access, path, size, wasm })
  const { end: aAt, pathAt, readAt, slab, writeAt } = input
  const ptr = slab.byteOffset
  const bAt = a && !upload ? put(slab, { at: aAt, data: a }) : aAt
  const stop = b ? put(slab, { at: bAt, data: b }) : bAt
  if (stream) slab.set(stream, stop)
  if (upload) machine.upload = upload
  try {
    const reply =
      wasm.zfs_call(
        handle,
        request.op,
        expected,
        start,
        end,
        Number(whole),
        ptr,
        cwd.length,
        ptr + readAt,
        read.length,
        ptr + writeAt,
        write.length,
        ptr + pathAt,
        aAt - pathAt,
        upload ? 0 : ptr + aAt,
        upload?.length ?? bAt - aAt,
        ptr + bAt,
        stop - bAt,
        0, // Wasm gathers disjoint runs into the volume's scratch buffer.
        stream ? ptr + stop : 0,
        stream?.length ?? 0,
        retry?.sequence ?? 0,
        typeof now === 'number' ? now : Number.NaN,
      ) >>> 0
    if (!machine.reply?.length || machine.reply.byteOffset !== reply)
      machine.reply = new Uint32Array(wasm.memory.buffer, reply, 14)
  } finally {
    if (upload) machine.upload = undefined
  }
  const words = machine.reply
  const status = words[0]!
  if (status >= 4) throw new HostError(errors[status] ?? 'unsupported')
  return words
}

// Only a private grant list and an immutable path can reuse their encoding. Growth
// detaches the view, so even a read with no payload must check the slab length.
function prepare(machine: Machine, options: prepare.Options): Input {
  const { access, path, wasm } = options
  const cached = machine.input
  if (
    cached?.access === access &&
    cached.path === path &&
    cached.slab.length >= cached.end + options.size
  )
    return cached

  const readAt = access.cwd.length
  const writeAt = readAt + access.read.length
  const pathAt = writeAt + access.write.length
  const size = pathAt + capacity(path) + options.size
  const ptr = wasm.zfs_input(machine.handle, size) >>> 0
  if (!ptr) throw new HostError('limit')
  machine.input = undefined
  const slab = new Uint8Array(wasm.memory.buffer, ptr, size)
  slab.set(access.cwd)
  slab.set(access.read, readAt)
  slab.set(access.write, writeAt)
  const end = put(slab, { at: pathAt, data: path })
  const input = {
    access,
    end,
    path: typeof path === 'string' ? path : undefined,
    pathAt,
    readAt,
    slab,
    writeAt,
  }
  machine.input = input
  return input
}

declare namespace prepare {
  type Options = {
    access: Access
    path: Bytes
    size: number
    wasm: Exports
  }
}

function put(slab: Uint8Array, options: { at: number; data: Bytes }) {
  const { at, data } = options
  if (typeof data === 'string')
    return data ? at + encoder.encodeInto(data, slab.subarray(at)).written : at
  slab.set(data, at)
  return at + lengthOf(data)
}

function pathOf(words: Uint32Array) {
  return decoder.decode(new Uint8Array(words.buffer, words[8]!, words[6]!))
}

function commit(machine: Machine, words: Uint32Array): Commit {
  if (words[0] === 1) return { status: 'conflict' }
  return { paths: [pathOf(words)], status: 'committed', version: machine.binding + words[1] }
}

function written(machine: Machine, words: Uint32Array): Committed<Uint8Array> {
  // A write returns a fresh path, but its private source view survives until memory grows.
  if (machine.name?.byteOffset !== words[8]! || machine.name.length !== words[6])
    machine.name = new Uint8Array(words.buffer, words[8]!, words[6]!)
  return {
    paths: [new Uint8Array(machine.name)],
    status: 'committed',
    version: machine.binding + words[1],
  }
}

function data(reply: Uint32Array) {
  return reply[5] ? new Uint8Array(reply.buffer, reply[7]!, reply[5]) : new Uint8Array()
}

function names(reply: Uint32Array) {
  return reply[5] ? decoder.decode(data(reply)).split('\0') : []
}

// The reply's mode, links and owners follow its nine words, then four nanosecond times.
function stats(reply: Uint32Array): Stats {
  const times = new BigInt64Array(reply.buffer, reply.byteOffset + 56, 4)
  const ms = (at: number) => {
    const ns = times[at]!
    return Number(ns / 1_000_000n) + Number(ns % 1_000_000n) / 1e6
  }
  const mode = reply[9]!
  return {
    atimeMs: ms(0),
    birthtimeMs: ms(3),
    ctimeMs: ms(2),
    gid: reply[12]!,
    mode,
    mtimeMs: ms(1),
    nlink: reply[10]!,
    size: reply[3]!,
    type: typeOf(mode),
    uid: reply[11]!,
  }
}

function typeOf(mode: number): Stats['type'] {
  if ((mode & 0o170000) === 0o040000) return 'directory'
  return (mode & 0o170000) === 0o120000 ? 'symlink' : 'file'
}

// Node reads a number as seconds.
function milliseconds(time: number | Date) {
  if (time instanceof Date) return time.getTime()
  return typeof time === 'number' ? time * 1000 : Number.NaN
}

// The bridge reads both times as little-endian nanoseconds. Whole milliseconds stay exact.
function times(atimeMs: number, mtimeMs: number) {
  const b = new Uint8Array(16)
  const view = new DataView(b.buffer)
  for (const [at, ms] of [
    [0, atimeMs],
    [8, mtimeMs],
  ] as const) {
    if (!Number.isFinite(ms) || Math.abs(ms) > 9.2e12) throw new HostError('invalid-range')
    const whole = Math.trunc(ms)
    view.setBigInt64(at, BigInt(whole) * 1_000_000n + BigInt(Math.round((ms - whole) * 1e6)), true)
  }
  return b
}

function id(value: number) {
  if (!Number.isInteger(value) || value < 0 || value > max) throw new HostError('invalid-range')
  return value
}

function bind(machine: Machine, access: Access): Files {
  function stat(path: string) {
    return call(machine, { access, op: Abi.fileOps.stat, path })
  }
  return {
    async access(path) {
      stat(path)
    },
    async appendFile(path, a) {
      const reply = call(machine, { access, op: Abi.fileOps.append, path, a })
      return written(machine, reply)
    },
    async chmod(path, mode) {
      call(machine, { access, op: Abi.fileOps.chmod, path, start: id(mode) & 0o7777 })
    },
    async chown(path, uid, gid) {
      call(machine, { access, op: Abi.fileOps.chown, path, start: id(uid), end: id(gid) })
    },
    async copyFile(path, a, options = {}) {
      call(machine, { access, op: Abi.fileOps.copy, path, a, start: options.exclusive ? 1 : 0 })
    },
    async cp(path, a, options = {}) {
      call(machine, {
        access,
        op: Abi.fileOps.copy,
        path,
        a,
        start: options.force === false ? 3 : 2,
        whole: options.recursive ?? false,
      })
    },
    async edit(file, options) {
      if (
        Object.keys(options).some(
          (k) => !['oldText', 'newText', 'replaceAll', 'request'].includes(k),
        )
      )
        throw new HostError('unsupported')
      const { replaceAll = false } = options
      if (!file || typeof replaceAll !== 'boolean') throw new HostError('unsupported')
      const reply = call(machine, {
        access,
        op: replaceAll ? Abi.fileOps.all : Abi.fileOps.edit,
        retry: options.request,
        file,
        path: text(file.path),
        a: text(options.oldText),
        b: text(options.newText),
      })
      if (reply[0] === 2) return { status: 'no-match' }
      if (reply[0] === 3) return { status: 'ambiguous' }
      return commit(machine, reply)
    },
    async glob(path) {
      return names(call(machine, { access, op: Abi.fileOps.glob, path }))
    },
    async link(path, a) {
      call(machine, { access, op: Abi.fileOps.link, path, a: text(a) })
    },
    async lstat(path) {
      return stats(call(machine, { access, op: Abi.fileOps.lstat, path }))
    },
    async lutimes(path, atime, mtime) {
      const b = times(milliseconds(atime), milliseconds(mtime))
      // A whole utimes sets the times of a final symbolic link instead of its target.
      call(machine, { access, op: Abi.fileOps.utimes, path, b, whole: true })
    },
    async mkdir(path, options = {}) {
      call(machine, { access, op: Abi.fileOps.mkdir, path, whole: options.recursive ?? false })
    },
    async mkdtemp(path) {
      return pathOf(call(machine, { access, op: Abi.fileOps.mkdtemp, path }))
    },
    readdir: (async (path: string, options: { withFileTypes?: boolean } = {}) => {
      const entries = names(call(machine, { access, op: Abi.fileOps.list, path }))
      if (!options.withFileTypes) return entries
      return entries.map((name) => ({
        name,
        type: stats(
          call(machine, {
            access,
            op: Abi.fileOps.lstat,
            path: path === '.' ? name : `${path}/${name}`,
          }),
        ).type,
      }))
    }) as Files['readdir'],
    readFile: (async (
      path: Bytes,
      options?: 'utf8' | { range?: { length: number; offset: bigint } },
    ) => {
      const range = options === 'utf8' ? undefined : options?.range
      const offset = range?.offset
      if (range !== undefined && (typeof offset !== 'bigint' || offset < 0n))
        throw new HostError('invalid-range')
      const start = offset === undefined ? 0 : Math.min(max, Number(offset))
      const end = range ? index(range.length) : max
      const reply = call(machine, { access, op: Abi.fileOps.read, path, start, end })
      return options === 'utf8'
        ? new TextDecoder(undefined, { ignoreBOM: true }).decode(data(reply))
        : new Uint8Array(data(reply))
    }) as Files['readFile'],
    async readlink(path) {
      return decoder.decode(data(call(machine, { access, op: Abi.fileOps.readlink, path })))
    },
    async readText(path, options = {}) {
      const { startLine = 1, lineCount = max } = options
      const reply = call(machine, {
        access,
        op: Abi.fileOps.text,
        path: text(path),
        start: index(startLine),
        end: index(lineCount),
      })
      const startByte = reply[2]!
      const length = reply[5]!
      return {
        file: {
          endByte: startByte + length,
          path: pathOf(reply),
          startByte,
          version: machine.binding + reply[1],
          whole: reply[4] === 1,
        } as File,
        lineCount: reply[3]!,
        startLine,
        text: length ? decoder.decode(new Uint8Array(reply.buffer, reply[7]!, length)) : '',
        truncated: false,
      }
    },
    async realpath(path) {
      return pathOf(stat(path))
    },
    async rename(path, a) {
      call(machine, { access, op: Abi.fileOps.rename, path, a })
    },
    async rm(path, options = {}) {
      call(machine, {
        access,
        op: Abi.fileOps.remove,
        path,
        whole: options.recursive ?? false,
        start: options.force ? 1 : 0,
      })
    },
    async rmdir(path, options = {}) {
      const whole = options.recursive ?? false
      call(machine, { access, op: Abi.fileOps.remove, path, whole, start: 4 })
    },
    async stat(path) {
      return stats(stat(path))
    },
    async symlink(target, path) {
      call(machine, { access, op: Abi.fileOps.symlink, path: text(path), a: text(target) })
    },
    async truncate(path, length = 0) {
      call(machine, { access, op: Abi.fileOps.truncate, path, start: index(length) })
    },
    async unlink(path) {
      call(machine, { access, op: Abi.fileOps.remove, path, start: 2 })
    },
    async utimes(path, atime, mtime) {
      const b = times(milliseconds(atime), milliseconds(mtime))
      call(machine, { access, op: Abi.fileOps.utimes, path, b })
    },
    async writeFile(path, data, options) {
      const mode = options?.mode
      if (mode !== undefined && mode !== 'create' && mode !== 'replace')
        throw new HostError('unsupported')
      const reply = call(machine, {
        access,
        op: mode
          ? { create: Abi.fileOps.put, replace: Abi.fileOps.overwrite }[mode]
          : Abi.fileOps.upsert,
        path,
        a: data,
      })
      if (reply[0] === 1) return { status: 'conflict' }
      return written(machine, reply)
    },
    async writeText(path, value) {
      const a = text(value)
      if (typeof path !== 'string')
        return commit(
          machine,
          call(machine, { access, op: Abi.fileOps.replace, file: path, path: text(path.path), a }),
        )
      return commit(machine, call(machine, { access, op: Abi.fileOps.create, path: text(path), a }))
    },
  }
}

// Node 24 lacks Uint8Array base64 methods, and the package supports Node 23.6.
function toBase64(bytes: Uint8Array) {
  let binary = ''
  for (let at = 0; at < bytes.length; at += 0x8000)
    binary += String.fromCharCode(...bytes.subarray(at, at + 0x8000))
  return btoa(binary)
}

function fromBase64(text: string) {
  const binary = atob(text)
  const bytes = new Uint8Array(binary.length)
  for (let at = 0; at < binary.length; at++) bytes[at] = binary.charCodeAt(at)
  return bytes
}

// Node runs inside the cell import. Only the independent volatile volume can answer synchronously.
function provide(machine: Machine, access: Access, request: FileRequest): Json {
  if (machine.stored) throw new HostError('unsupported')
  // Writes stamp the cell's clock, so a deterministic cell repeats its file times.
  const { time } = request
  if ('from' in request) {
    call(machine, { access, op: Abi.fileOps[request.op], path: request.from, a: request.to, time })
    return {}
  }
  const { path } = request
  if (request.op === 'read') {
    try {
      const meta = stats(call(machine, { access, op: Abi.fileOps.lstat, path }))
      const { size: _, type, ...fields } = meta
      if (type === 'directory') return { kind: 'dir', ...fields }
      if (type === 'symlink') {
        const target = decoder.decode(
          data(call(machine, { access, op: Abi.fileOps.readlink, path })),
        )
        return { kind: 'link', target, ...fields }
      }
      const bytes = toBase64(data(call(machine, { access, op: Abi.fileOps.read, path })))
      return { kind: 'file', ...fields, data: bytes }
    } catch (error) {
      if (error instanceof HostError && error.code === 'not-found') return { kind: 'none' }
      throw error
    }
  }
  if (request.op === 'list') {
    const entries = names(call(machine, { access, op: Abi.fileOps.list, path }))
    return {
      entries: entries.map((name) => {
        const entry = stats(
          call(machine, { access, op: Abi.fileOps.lstat, path: `${path}/${name}` }),
        )
        return [name, { directory: 'dir', file: 'file', symlink: 'link' }[entry.type]]
      }),
    }
  }
  if (request.op === 'chmod')
    call(machine, { access, op: Abi.fileOps.chmod, path, start: request.mode & 0o7777, time })
  else if (request.op === 'chown')
    call(machine, {
      access,
      op: Abi.fileOps.chown,
      path,
      start: request.uid,
      end: request.gid,
      time,
    })
  else if (request.op === 'utimes' || request.op === 'lutimes')
    call(machine, {
      access,
      op: Abi.fileOps.utimes,
      path,
      b: times(request.atime, request.mtime),
      time,
      whole: request.op === 'lutimes',
    })
  else if (request.op === 'symlink')
    call(machine, { access, op: Abi.fileOps.symlink, path, a: request.target, time })
  else if ('data' in request)
    call(machine, {
      access,
      path,
      op: request.op === 'append' ? Abi.fileOps.append : Abi.fileOps.upsert,
      a: fromBase64(request.data),
      time,
    })
  // The Node adapter checks recursion and existence before publishing the tree operation.
  else
    call(machine, {
      access,
      path,
      op: request.op === 'mkdir' ? Abi.fileOps.mkdir : Abi.fileOps.remove,
      whole: true,
      time,
    })
  return {}
}

function narrow(access: Access, options: Options) {
  const { cwd, permissions } = options
  if (
    permissions !== undefined &&
    (!permissions ||
      typeof permissions !== 'object' ||
      Array.isArray(permissions) ||
      Object.keys(permissions).some((k) => !['env', 'net', 'read', 'write'].includes(k)))
  )
    throw new HostError('unsupported')
  // Only a value that names file roots replaces them. Env and net alone leave them unchanged.
  const files = !!permissions && ('read' in permissions || 'write' in permissions)
  return {
    cwd: cwd === undefined ? access.cwd : bytes(text(cwd)),
    read: files ? roots(permissions.read) : access.read,
    write: files ? roots(permissions.write) : access.write,
  }
}

function view(machine: Machine, access: Access): View {
  function files(grant: Access) {
    const fs = bind(machine, grant)
    return machine.stored ? machine.stored.wrap(fs) : fs
  }
  function paths(data: Uint8Array) {
    return Object.freeze(data.length ? decoder.decode(data).split('\0') : [])
  }
  return {
    cwd: decoder.decode(access.cwd),
    permissions: Object.freeze({ read: paths(access.read), write: paths(access.write) }),
    fs: files(access),
    provider: (request) => provide(machine, access, request),
    during: (revoked) => files({ ...access, revoked }),
    script: (options) => script(machine, access, options),
    scope(options, revoked) {
      const next = narrow(access, options)
      call(machine, { access, op: Abi.fileOps.scope, path: next.cwd, a: next.read, b: next.write })
      return view(machine, { ...next, revoked })
    },
  }
}

const lossy = new TextDecoder()

// The bridge reads the source and the three grant lists from one slab, in that order.
function script(machine: Machine, access: Access, options: Script): Shell.Result {
  const { handle, wasm } = machine
  if (!wasm || access.revoked?.aborted) throw new HostError('closed')
  if (!wasm.zsh_exec || machine.stored) throw new HostError('unsupported')
  const source = encoder.encode(text(options.source))
  if (source.length > 65536) throw new HostError('limit')
  const { cwd, read, write } = access
  const size = source.length + cwd.length + read.length + write.length
  const ptr = wasm.zfs_input(handle, size) >>> 0
  if (!ptr) throw new HostError('limit')
  // The script overwrites the slab that cached grants and paths borrow.
  machine.input = undefined
  const slab = new Uint8Array(wasm.memory.buffer, ptr, size)
  slab.set(source)
  slab.set(cwd, source.length)
  slab.set(read, source.length + cwd.length)
  slab.set(write, source.length + cwd.length + read.length)
  const reply =
    wasm.zsh_exec(
      handle,
      source.length,
      cwd.length,
      read.length,
      write.length,
      Number(options.files),
      options.fuel,
      options.memoryBytes,
    ) >>> 0
  const words = new Uint32Array(wasm.memory.buffer, reply, 9)
  const status = words[0]!
  if (status !== 0) throw new HostError(errors[status] ?? 'unsupported')
  const stream = (at: number, length: number) =>
    lossy.decode(new Uint8Array(wasm.memory.buffer, at, length))
  return {
    exitCode: words[3]!,
    stderr: stream(words[8]!, words[6]!),
    stdout: stream(words[7]!, words[5]!),
  }
}

// Statuses and operation codes match `Call` in src/files/bridge.zig.
const failures: Readonly<Record<string, number>> = {
  EACCES: 6,
  EEXIST: 2,
  EISDIR: 4,
  ENOENT: 1,
  ENOTDIR: 3,
  ENOTEMPTY: 5,
}
const kinds = { directory: 1, file: 0 } as const

function serve(backend: Backend, wasm: Exports, call: number[]): number {
  const [op, path, pathLength, arg, argLength, sink] = call as [
    number,
    number,
    number,
    number,
    number,
    number,
  ]
  const memory = (at: number, length: number) => new Uint8Array(wasm.memory.buffer, at, length)
  const kind = (type: unknown) => {
    if (type !== 'directory' && type !== 'file') throw new TypeError('kind')
    return kinds[type]
  }
  function reply(data: Uint8Array) {
    if (!(data instanceof Uint8Array)) throw new TypeError('bytes')
    if (data.length === 0) return
    const at = wasm.zfs_sink_reserve(sink, data.length)
    if (!at) throw new RangeError('reply')
    memory(at, data.length).set(data)
  }
  try {
    const name = decoder.decode(memory(path, pathLength))
    if (op === Abi.backendOps.read) reply(backend.read(name))
    else if (op === Abi.backendOps.write) backend.write(name, memory(arg, argLength).slice())
    else if (op === Abi.backendOps.list) {
      const parts: number[] = []
      for (const entry of backend.list(name)) {
        const bytes = encoder.encode(entry.name)
        if (!bytes.length || bytes.includes(0) || bytes.includes(47)) throw new TypeError('name')
        parts.push(kind(entry.type), ...bytes, 0)
      }
      reply(Uint8Array.from(parts))
    } else if (op === Abi.backendOps.stat) {
      const stat = backend.stat(name)
      const bytes = new Uint8Array(9)
      bytes[0] = kind(stat.type)
      new DataView(bytes.buffer).setBigUint64(1, BigInt(stat.size), true)
      reply(bytes)
    } else if (op === Abi.backendOps.mkdir) backend.mkdir(name)
    else if (op === Abi.backendOps.remove) backend.remove(name)
    else if (op === Abi.backendOps.rename)
      backend.rename(name, decoder.decode(memory(arg, argLength)))
    else return 7
    return 0
  } catch (error) {
    const code = (error as { code?: unknown } | null)?.code
    return typeof code === 'string' && Object.hasOwn(failures, code) ? failures[code]! : 7
  }
}

/** Load the independent filesystem module only for a sandbox that installs it. */
export async function create(
  options: Options & {
    backend?: Backend | undefined
    /** The sandbox's wall clock in milliseconds, which file times read. */
    clock?: (() => number) | undefined
    root?: string | undefined
    files?: Readonly<Record<string, Bytes>>
    module?: WebAssembly.Module
    /** Load the image that also runs shell scripts. */
    shell?: boolean | undefined
    claim: boolean
    id: string | undefined
    store: Store | undefined
  },
) {
  if (
    options.files !== undefined &&
    (!options.files || typeof options.files !== 'object' || Array.isArray(options.files))
  )
    throw new HostError('unsupported')
  const backend = options.backend
  if (backend !== undefined && (options.store || !backend || typeof backend !== 'object'))
    throw new HostError('unsupported')
  if (options.root !== undefined && (!backend || typeof options.root !== 'string'))
    throw new HostError('unsupported')
  const binding = crypto.randomUUID() + ':'
  const image = (() => {
    if (options.shell) return './zembed-sh.wasm'
    if (options.store) return './zembed-store.wasm'
    return './zembed-fs.wasm'
  })()
  const instance = await WebAssembly.instantiate(options.module ?? (await Wasm.compile(image)), {
    zfs: {
      copy(dest: number, offset: number, length: number) {
        const source = machine.upload!
        // Reservation can grow memory. Capture only the sandbox so close releases it.
        new Uint8Array(machine.wasm!.memory.buffer, dest, length).set(
          source.subarray(offset, offset + length),
        )
      },
      backend(_handle: number, ...call: number[]) {
        return backend ? serve(backend, machine.wasm!, call) : 7
      },
    },
  })
  const wasm = instance.exports as unknown as Exports
  const handle = wasm.zfs_open()
  if (!handle) throw new HostError('limit')
  const machine: Machine = { binding, clock: options.clock, handle, wasm }
  const root = encoder.encode(options.root ?? '/work')
  if (backend) {
    const at = wasm.zfs_input(handle, root.length)
    if (!at) throw new HostError('limit')
    new Uint8Array(wasm.memory.buffer, at, root.length).set(root)
    const status = wasm.zfs_backend(handle, root.length)
    if (status) {
      wasm.zfs_close(handle)
      throw new HostError(errors[status] ?? 'unsupported')
    }
  }
  const access = { cwd: root, read: root, write: root }
  try {
    for (const [path, a] of Object.entries(options.files ?? {}))
      call(machine, { access, op: Abi.fileOps.seed, path, a })
    const next = narrow(access, options)
    if (options.store) {
      const { open } = await import('./Stored.js')
      machine.input = undefined
      machine.stored = await open(wasm, {
        access: next,
        claim: options.claim,
        errors,
        handle,
        id: options.id!,
        store: options.store,
      })
      machine.binding = machine.stored.binding
    }
    call(machine, { access, op: Abi.fileOps.scope, path: next.cwd, a: next.read, b: next.write })
    if (machine.stored) await machine.stored.publish()
    return {
      view: view(machine, next),
      async close() {
        if (machine.stored) await machine.stored.close()
        machine.wasm?.zfs_close(handle)
        machine.input = undefined
        machine.name = undefined
        machine.reply = undefined
        machine.wasm = undefined
      },
    }
  } catch (error) {
    wasm.zfs_close(handle)
    throw error
  }
}
