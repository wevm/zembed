/** Translate SDK calls to the private volume ABI. One synchronous call owns the slab. @module */
import type { FileAction, FileReply } from '../Command.js'
import type {
  Bytes,
  Commit,
  Committed,
  File,
  Files,
  Handle,
  Match,
  Permissions,
  Scan,
} from '../Files.js'
import type { Changes, Entry, Owner } from '../Forks.js'
import * as Mount from '../Mount.js'
import { HostError, type Limits, type Store } from '../Os.js'
import type { Inspection, Reason, Shell } from '../Shell.js'
import * as Live from './Mount.js'
import type { Mounted, ShellCommand } from './Python.js'
import * as Checkpoint from './Shell.js'
import type * as Stored from './Stored.js'
import * as Wasm from './Wasm.js'

const encoder = new TextEncoder()
const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })
const max = 0xffffffff
// Wire order matches src/files/volume.zig and bridge.zig.
const op = {
  scope: 0,
  seed: 1,
  read: 2,
  text: 3,
  append: 4,
  create: 5,
  replace: 6,
  edit: 7,
  all: 8,
  put: 9,
  overwrite: 10,
  glob: 16,
  grep: 17,
  patch: 18,
  rename: 19,
  rm: 20,
  open: 21,
  readHandle: 22,
  dup: 23,
  close: 24,
  list: 25,
  snapshot: 40,
  load: 41,
  diff: 42,
  apply: 43,
} as const
const errors: Readonly<Record<number, HostError['code']>> = {
  4: 'denied',
  5: 'limit',
  6: 'invalid-path',
  7: 'invalid-range',
  8: 'invalid-text',
  9: 'unsupported',
  10: 'not-found',
  11: 'syntax',
  32: 'already-exists',
  33: 'corrupt',
  34: 'gap',
  35: 'mismatch',
  36: 'ownership-lost',
  37: 'retired',
  38: 'storage',
  39: 'uncertain',
}

type Exports = {
  memory: WebAssembly.Memory
  zfs_call(...args: number[]): number
  zfs_close(handle: number): void
  zfs_input(handle: number, size: number): number
  zfs_open(): number
  zsh_call(handle: number, ptr: number, length: number): number
  zsh_registered(ptr: number, length: number): number
}
type Access = { cwd: Uint8Array; read: Uint8Array; write: Uint8Array }
type Request = {
  access: Access
  op: number
  path: Bytes
  a?: Bytes
  b?: Bytes
  file?: File
  retry?: { sequence: number; stream: string } | undefined
  revision?: number
  start?: number
  end?: number
  whole?: boolean
}
type Machine = {
  binding: string
  checkpoint?: ReturnType<typeof Checkpoint.open> | undefined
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
type ShellGrants = {
  files: boolean
  limits: Required<Limits>
  live?: {
    binding: Mount.Binding
    check(grants: Mount.Grants, request: Omit<Mount.Request, 'id'>): void
    claim(): Promise<Mount.Session>
    grants: Mount.Grants
  }
  programs: readonly string[] | null
  // Absent means unregistered. Null keeps discovery but grants no execution.
  python?: ShellCommand | null
}

type JobKind = FileAction['kind'] | 'list' | 'rename' | 'rm'

/** One restricted view of the machine's shared volume. */
export type View = {
  /** Direct operations on the view's paths. */
  fs: Files
  /** Complete one job request under this view's access, without yielding during a write. */
  job(request: { data: Uint8Array; kind: JobKind; path: Uint8Array }): FileReply
  /** Query the interpreter's command registry without dispatch. */
  registered(name: string): boolean
  /** Validate a narrower path grant. */
  scope(options: Options): View
  /** Bind the embedded interpreter to this view of the volume. */
  shell(grants: ShellGrants): Shell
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

function call(machine: Machine, request: Request) {
  const { access, file } = request
  const { cwd, read, write } = access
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
  const expected = file ? revisionOf(machine, file.version) : (request.revision ?? 0)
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
    (request.op === op.put || request.op === op.overwrite || request.op === op.seed)
      ? borrow(a)
      : undefined
  const { handle, wasm } = machine
  if (!wasm) throw new HostError('closed')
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
      ) >>> 0
    if (!machine.reply?.length || machine.reply.byteOffset !== reply)
      machine.reply = new Uint32Array(wasm.memory.buffer, reply, 9)
  } finally {
    if (upload) machine.upload = undefined
  }
  const words = machine.reply
  const status = words[0]!
  if (request.op === op.patch && status === 16) return words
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

function scan(options: Scan) {
  const { maxBytes = 67108864, maxEntries = 16384, maxResults = 4096, path } = options
  return {
    end: index(maxResults),
    path: text(path),
    revision: index(maxEntries),
    start: index(maxBytes),
  }
}

// Variable-length UTF-8 names can leave every subsequent integer unaligned.
function records(reply: Uint32Array, grep = false) {
  const data = new DataView(reply.buffer, reply[5] ? reply[7]! : 0, reply[5]!)
  const matches: Match[] = []
  const paths: string[] = []
  let at = 0
  function word() {
    if (at + 4 > data.byteLength) throw new HostError('unsupported')
    at += 4
    return data.getUint32(at - 4, true)
  }

  for (let i = 0; i < reply[3]!; i++) {
    const length = word()
    if (at + length > data.byteLength) throw new HostError('unsupported')
    const path = decoder.decode(new Uint8Array(data.buffer, data.byteOffset + at, length))
    at += length
    if (grep) matches.push({ path, line: word(), startByte: word(), endByte: word() })
    else paths.push(path)
  }
  if (at !== data.byteLength) throw new HostError('unsupported')
  return { matches, paths, truncated: reply[4] === 0 }
}

function copy(reply: Uint32Array) {
  if (!reply[5]) return new Uint8Array()
  return new Uint8Array(new Uint8Array(reply.buffer, reply[7]!, reply[5]))
}

function offsetOf(offset: bigint) {
  if (typeof offset !== 'bigint' || offset < 0n) throw new HostError('invalid-range')
  return Math.min(max, Number(offset))
}

function handle(machine: Machine, options: { access: Access; id: number }): Handle {
  const { access, id } = options
  if (!id) throw new HostError('unsupported')
  const request = { access, path: '', revision: id }
  function read(length: number, offset: bigint | undefined) {
    return call(machine, {
      ...request,
      op: op.readHandle,
      start: offset === undefined ? 0 : offsetOf(offset),
      end: index(length),
      whole: offset !== undefined,
    })
  }

  const file: Handle = {
    async close() {
      call(machine, { ...request, op: op.close })
    },
    async dup() {
      const reply = call(machine, { ...request, op: op.dup })
      return handle(machine, { access, id: reply[3]! })
    },
    async read(options) {
      return copy(read(options.length, options.offset))
    },
    async readInto(options) {
      // Resolve both getters and validate the destination before advancing the cursor.
      const { buffer, offset } = options
      const prototype = Uint8Array.prototype
      if (Reflect.get(prototype, Symbol.toStringTag, buffer) !== 'Uint8Array')
        throw new HostError('invalid-range')
      const length = Reflect.get(prototype, 'byteLength', buffer)
      if (!length) {
        // Detached and out-of-bounds views report zero too. The intrinsic rejects both.
        try {
          prototype.values.call(buffer)
        } catch {
          throw new HostError('invalid-range')
        }
      }
      const reply = read(length, offset)
      const count = reply[5]!
      if (count) prototype.set.call(buffer, new Uint8Array(reply.buffer, reply[7]!, count))
      return count
    },
  }

  // Both open and dup issue handles here. Keep every cursor access on the owner's queue.
  const stored = machine.stored
  if (!stored) return file
  return {
    close: () => stored.run(file.close, undefined),
    dup: () => stored.run(file.dup, undefined),
    read: (input) => stored.run(file.read, input),
    async readInto(input) {
      // Capture the destination at admission but validate it after the owner check.
      const { buffer, offset } = input
      const destination = offset === undefined ? { buffer } : { buffer, offset }
      return stored.run(() => file.readInto(destination), undefined)
    },
  }
}

type Writes = Pick<Files, 'appendFile' | 'applyPatch' | 'edit' | 'writeFile' | 'writeText'>

function writes(machine: Machine, access: Access): Writes {
  return {
    async appendFile(options) {
      const reply = call(machine, { access, op: op.append, path: options.path, a: options.data })
      return written(machine, reply)
    },
    async applyPatch(options) {
      const reply = call(machine, {
        access,
        op: op.patch,
        revision: revisionOf(machine, options.ifVersion),
        path: text(options.path),
        a: text(options.patch),
      })
      if (reply[0] === 1) return { status: 'conflict' }
      if (reply[0] === 2) return { status: 'no-match' }
      if (reply[0] === 16) return { status: 'invalid-patch' }
      return {
        paths: records(reply).paths,
        status: 'committed',
        version: machine.binding + reply[1],
      }
    },
    async edit(options) {
      if (
        Object.keys(options).some(
          (k) => !['file', 'oldText', 'newText', 'replaceAll', 'request'].includes(k),
        )
      )
        throw new HostError('unsupported')
      const { file, replaceAll = false } = options
      if (!file || typeof replaceAll !== 'boolean') throw new HostError('unsupported')
      const reply = call(machine, {
        access,
        op: replaceAll ? op.all : op.edit,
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
    async writeFile(options) {
      const { mode, path, data } = options
      if (mode !== 'create' && mode !== 'replace') throw new HostError('unsupported')
      const reply = call(machine, {
        access,
        op: mode === 'create' ? op.put : op.overwrite,
        path,
        a: data,
      })
      if (reply[0] === 1) return { status: 'conflict' }
      return written(machine, reply)
    },
    async writeText(options) {
      if (Object.keys(options).some((k) => !['file', 'path', 'text'].includes(k)))
        throw new HostError('unsupported')
      const { file, path } = options
      if ('file' in options && (!file || 'path' in options)) throw new HostError('unsupported')
      const a = text(options.text)
      if (file)
        return commit(
          machine,
          call(machine, { access, op: op.replace, file, path: text(file.path), a }),
        )
      return commit(machine, call(machine, { access, op: op.create, path: text(path), a }))
    },
  }
}

function bind(machine: Machine, access: Access): Files {
  return {
    ...writes(machine, access),
    async glob(options) {
      const reply = call(machine, {
        access,
        op: op.glob,
        ...scan(options),
        a: text(options.pattern),
      })
      const { paths, truncated } = records(reply)
      return { paths, truncated }
    },
    async grep(options) {
      const reply = call(machine, { access, op: op.grep, ...scan(options), a: text(options.text) })
      const { matches, truncated } = records(reply, true)
      return { matches, truncated }
    },
    async open(options) {
      const reply = call(machine, { access, op: op.open, path: options.path })
      return handle(machine, { access, id: reply[3]! })
    },
    async readFile(options) {
      const { path, range } = options
      if (range === null) throw new HostError('invalid-range')
      const start = range === undefined ? 0 : offsetOf(range.offset)
      const end = range ? index(range.length) : max
      return copy(call(machine, { access, op: op.read, path, start, end }))
    },
    async readText(options) {
      const { path, startLine = 1, lineCount = max } = options
      const reply = call(machine, {
        access,
        op: op.text,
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
    async rename(options) {
      call(machine, { access, op: op.rename, path: options.path, a: options.to })
    },
    async rm(options) {
      call(machine, { access, op: op.rm, path: options.path })
    },
  }
}

function shellInput(machine: Machine, input: Uint8Array) {
  const { handle, wasm } = machine
  if (!wasm) throw new HostError('closed')
  // Both registry lookups and scripts overwrite the cached filesystem path and grants.
  machine.input = undefined
  const ptr = wasm.zfs_input(handle, input.length) >>> 0
  if (!ptr) throw new HostError('limit')
  new Uint8Array(wasm.memory.buffer, ptr, input.length).set(input)
  return { handle, ptr, wasm }
}

function shellCall(machine: Machine, request: shellCall.Request) {
  const { access, execute, grants, options } = request
  const { files, limits, live, programs, python } = grants
  if (!machine.wasm) throw new HostError('closed')
  if (programs && !programs.includes('sh')) throw new HostError('denied')
  if (
    !options ||
    typeof options !== 'object' ||
    Array.isArray(options) ||
    Object.keys(options).some((key) => key !== 'source')
  )
    throw new HostError('unsupported')
  const source = text(options.source)
  if (source.length > 64 << 10) throw new HostError('limit')

  // The script header precedes four spans, then a count and the granted names.
  const spans = [encoder.encode(source), access.cwd, access.read, access.write]
  const names = programs?.map((name) => encoder.encode(name)) ?? []
  let length = 17 + 4
  for (const span of spans) length += 4 + span.length
  for (const name of names) length += 4 + name.length
  if (length > 512 << 10) throw new HostError('limit')
  const input = new Uint8Array(length)
  const view = new DataView(input.buffer)
  input[0] = 2
  input[1] = Number(execute)
  input[2] = Number(files)
  input[3] = live ? Live.rights(live.grants) : 0
  if (python !== undefined) input[4] = python ? 2 : 1
  view.setUint32(5, limits.memoryBytes, true)
  view.setBigUint64(9, BigInt(limits.fuel), true)

  let offset = 17
  function write(span: Uint8Array) {
    view.setUint32(offset, span.length, true)
    input.set(span, offset + 4)
    offset += 4 + span.length
  }
  for (const span of spans) write(span)
  view.setUint32(offset, names.length, true)
  offset += 4
  for (const name of names) write(name)
  return shellStep(machine, input)
}

function shellStep(machine: Machine, input: Uint8Array) {
  const { handle, ptr, wasm } = shellInput(machine, input)
  if (!wasm.zsh_call) throw new HostError('unsupported')
  const reply = wasm.zsh_call(handle, ptr, input.length) >>> 0
  const words = new Uint32Array(wasm.memory.buffer, reply, 9)
  if (words[0]) throw new HostError(errors[words[0]] ?? 'unsupported')
  try {
    const data = new Uint8Array(words.buffer, words[7]!, words[5]!)
    if (data[0] === 0) {
      // Both streams must outlive the next command, even if it grows Wasm memory.
      const split = 6 + new DataView(data.buffer, data.byteOffset, data.length).getUint32(2, true)
      if (split > data.length) throw new HostError('unsupported')
      return {
        result: { exitCode: data[1]!, stderr: data.slice(split), stdout: data.slice(6, split) },
      }
    }
    return { json: JSON.parse(decoder.decode(data)) as unknown }
  } catch {
    throw new HostError('unsupported')
  }
}

declare namespace shellCall {
  type Request = {
    access: Access
    execute: boolean
    grants: ShellGrants
    options: { source: string }
  }
}

function frame(token: number, data?: Uint8Array) {
  // Only a drop omits data. Successful writes resume with an empty payload.
  const input = new Uint8Array(5 + (data?.length ?? 0))
  new DataView(input.buffer).setUint32(1, token, true)
  if (data) input.set(data, 5)
  else input[0] = 1
  return input
}

type Delivery = {
  bytes: Uint8Array
  op: 'append' | 'list' | 'read' | 'remove' | 'replace' | 'write'
  path: string
}

function shellDelivery(request: object): Delivery {
  if (!('op' in request && 'path' in request && 'bytes' in request))
    throw new HostError('unsupported')
  const { op, path } = request
  if (
    typeof path !== 'string' ||
    (op !== 'append' && op !== 'list' && op !== 'read' && op !== 'remove' && op !== 'replace')
  )
    throw new HostError('unsupported')

  return { bytes: Checkpoint.stream(request.bytes), op, path }
}

async function deliver(session: Mount.Session, request: Delivery) {
  const { bytes, op, path } = request
  const empty = new Uint8Array()
  if (op === 'remove' || op === 'replace' || op === 'write') {
    const read = await session
      .execute({ bytes: empty, id: crypto.randomUUID(), op: 'read', path })
      .catch((error: unknown) => {
        if (error instanceof Mount.MountError && error.code === 'not-found') return undefined
        throw error
      })
    if (!read && op === 'remove') return empty
    const id = crypto.randomUUID()
    const action = op === 'write' ? 'replace' : op
    const receipt = await session.execute(
      read
        ? { bytes, expectedRevision: read.revision, id, op: action, path }
        : { bytes, id, op: 'create', path },
    )
    if (receipt.bytes.length !== bytes.length || !bytes.every((b, i) => b === receipt.bytes[i]))
      throw new Mount.MountError('invalid')
    return empty
  }
  const result = await session.execute({ bytes, id: crypto.randomUUID(), op, path })
  if (op === 'list' || op === 'read') return result.bytes
  const start = result.bytes.length - bytes.length
  if (!bytes.every((b, i) => b === result.bytes[start + i])) throw new Mount.MountError('invalid')
  return empty
}

function names(input: unknown): input is readonly string[] {
  return Array.isArray(input) && input.every((name) => typeof name === 'string')
}

async function runPython(
  request: object,
  options: { command: ShellGrants['python']; mounted: Mounted },
) {
  const { command, mounted } = options
  if (!command) throw new HostError('denied')
  if (!('argv' in request && 'fuel' in request)) throw new HostError('unsupported')
  const { argv, fuel } = request
  if (!names(argv) || typeof fuel !== 'number' || !Number.isSafeInteger(fuel))
    throw new HostError('unsupported')

  const result = await command({ argv, fuel, mounted })
  if (result.code < 0 || result.code > 255) throw new HostError('unsupported')
  const stdout = encoder.encode(result.stdout)
  const stderr = encoder.encode(result.stderr)
  const data = new Uint8Array(5 + stdout.length + stderr.length)
  data[0] = result.code
  new DataView(data.buffer).setUint32(1, stdout.length, true)
  data.set(stdout, 5)
  data.set(stderr, 5 + stdout.length)
  return data
}

async function runShell(machine: Machine, request: shellCall.Request) {
  const { live } = request.grants
  let session: Mount.Session | undefined
  const mounted: Mounted = async (event) => {
    if (!live) return 'denied'
    const { data, kind, path } = event
    const bytes = encoder.encode(data)
    try {
      // Append checks write rights without a revision or a requirement for create support.
      live.check(live.grants, { bytes, op: kind === 'write' ? 'append' : kind, path })
    } catch (error) {
      if (
        error instanceof Mount.MountError &&
        (error.code === 'denied' || error.code === 'invalid')
      )
        return 'denied'
      throw error
    }
    session ??= await live.claim()
    try {
      return await deliver(session, { bytes, op: kind, path })
    } catch (error) {
      if (kind === 'read' && error instanceof Mount.MountError && error.code === 'not-found')
        return 'missing'
      throw error
    }
  }
  let step = shellCall(machine, request)
  // Each yield consumes shell fuel and owns one token until resume or drop.
  while (!step.result) {
    const reply = step.json
    if (!reply || typeof reply !== 'object' || !('token' in reply)) {
      // A host can supply a compiled module that still returns JSON streams.
      return Checkpoint.result(reply)
    }
    const { token } = reply
    if (typeof token !== 'number' || !Number.isInteger(token) || token < 0 || token > max)
      throw new HostError('unsupported')
    try {
      if ('op' in reply && reply.op === 'python') {
        const data = await runPython(reply, { command: request.grants.python, mounted })
        step = shellStep(machine, frame(token, data))
        continue
      }
      if (!live) throw new HostError('denied')
      session ??= await live.claim()
      const data = await deliver(session, shellDelivery(reply))
      step = shellStep(machine, frame(token, data))
    } catch (error) {
      try {
        if (machine.wasm) shellStep(machine, frame(token))
      } catch {
        // A failed resume can consume its token. Keep the original failure.
      }
      throw error
    }
  }
  return step.result
}

function inspection(value: unknown): Inspection {
  function reason(item: unknown): item is Reason {
    return (
      !!item &&
      typeof item === 'object' &&
      'code' in item &&
      typeof item.code === 'string' &&
      'offset' in item &&
      Number.isSafeInteger(item.offset)
    )
  }
  if (
    !value ||
    typeof value !== 'object' ||
    !('commands' in value) ||
    !names(value.commands) ||
    !('missing' in value) ||
    !names(value.missing) ||
    !('reasons' in value) ||
    !Array.isArray(value.reasons) ||
    !value.reasons.every(reason) ||
    !('supported' in value) ||
    typeof value.supported !== 'boolean'
  )
    throw new HostError('unsupported')
  const { commands, missing, reasons, supported } = value
  return { commands, missing, reasons, supported }
}

function narrow(access: Access, options: Options) {
  const { cwd, permissions } = options
  if (
    permissions !== undefined &&
    (!permissions ||
      typeof permissions !== 'object' ||
      Array.isArray(permissions) ||
      Object.keys(permissions).some((k) => !['clock', 'net', 'read', 'write'].includes(k)))
  )
    throw new HostError('unsupported')
  return {
    cwd: cwd === undefined ? access.cwd : bytes(text(cwd)),
    read: permissions ? roots(permissions.read) : access.read,
    write: permissions ? roots(permissions.write) : access.write,
  }
}

function view(machine: Machine, access: Access): View {
  const fs = bind(machine, access)
  return {
    fs: machine.stored ? machine.stored.wrap(fs) : fs,
    job(request) {
      if (machine.stored) throw new HostError('unsupported')
      const { data, kind, path } = request
      try {
        if (kind === 'read') {
          // Probe one byte beyond the scheduler's reply limit. Never return a silent prefix.
          const reply = call(machine, { access, op: op.read, path, end: 65537 })
          return { bytes: record(reply), type: 'ok' }
        }
        if (kind === 'list') {
          const reply = call(machine, { access, op: op.list, path })
          return { bytes: record(reply), type: 'ok' }
        }
        const result = call(machine, {
          access,
          op: kind === 'write' ? op.put : op[kind],
          path,
          a: data,
        })
        if (kind === 'write' && result[0] === 1)
          call(machine, { access, op: op.overwrite, path, a: data })
        return { bytes: new Uint8Array(), type: 'ok' }
      } catch (error) {
        if (!(error instanceof HostError)) throw error
        if (error.code === 'not-found') return { type: 'missing' }
        if (error.code === 'denied' || error.code === 'invalid-path') return { type: 'denied' }
        throw error
      }
    },
    registered(name) {
      const input = bytes(name)
      const { ptr, wasm } = shellInput(machine, input)
      if (!wasm.zsh_registered) throw new HostError('unsupported')
      return wasm.zsh_registered(ptr, input.length) === 1
    },
    scope(options) {
      const next = narrow(access, options)
      call(machine, { access, op: op.scope, path: next.cwd, a: next.read, b: next.write })
      return view(machine, next)
    },
    shell(grants) {
      if (machine.stored) throw new HostError('unsupported')
      return {
        async advance(options) {
          if (!machine.wasm) throw new HostError('closed')
          const { limits, live, programs } = grants
          if (!live?.grants.read || !programs?.includes('sh')) throw new HostError('denied')
          if (
            !options ||
            Object.keys(options).some((key) => !['job', 'source', 'store'].includes(key))
          )
            throw new HostError('unsupported')
          const { job, source, store } = options
          if (text(source).length > 64 << 10) throw new HostError('limit')
          return Checkpoint.advance(
            { job: text(job), source, store },
            {
              ...live,
              cwd: decoder.decode(access.cwd),
              fuel: limits.fuel,
              image() {
                if (!machine.wasm) throw new HostError('closed')
                return (machine.checkpoint ??= Checkpoint.open())
              },
              memory: limits.memoryBytes,
              pipeBytes: limits.pipeBytes,
              programs: [...new Set(['fs', ...programs])].sort(),
              read: decoder.decode(access.read),
              write: decoder.decode(access.write),
            },
          )
        },
        async exec(options) {
          return runShell(machine, { access, execute: true, grants, options })
        },
        async inspect(options) {
          return inspection(shellCall(machine, { access, execute: false, grants, options }).json)
        },
      }
    },
  }
}

function open(module: WebAssembly.Module) {
  const binding = crypto.randomUUID() + ':'
  const instance = new WebAssembly.Instance(module, {
    zfs: {
      copy(dest: number, offset: number, length: number) {
        const source = machine.upload!
        // Reservation can grow memory. Capture only the machine so close releases it.
        new Uint8Array(machine.wasm!.memory.buffer, dest, length).set(
          source.subarray(offset, offset + length),
        )
      },
    },
  })
  const wasm = instance.exports as unknown as Exports
  const handle = wasm.zfs_open()
  if (!handle) throw new HostError('limit')
  const machine: Machine = { binding, handle, wasm }
  return machine
}

function close(machine: Machine) {
  machine.wasm?.zfs_close(machine.handle)
  machine.checkpoint = undefined
  machine.input = undefined
  machine.name = undefined
  machine.reply = undefined
  machine.wasm = undefined
}

function record(reply: Uint32Array) {
  const length = reply[5]!
  if (length > 16 << 20) throw new HostError('limit')
  if (reply[0] !== 0 || reply[7]! + length > reply.buffer.byteLength)
    throw new HostError('unsupported')
  return new Uint8Array(new Uint8Array(reply.buffer, reply[7]!, length))
}

// A review outlives both Wasm instances. Keep the wire bytes off the public object graph.
class Review {
  readonly #binding: string
  readonly #data: Uint8Array
  readonly entries: readonly Entry[]

  constructor(binding: string, data: Uint8Array) {
    this.#binding = binding
    this.#data = data
    this.entries = entriesOf(data)
    // Keep the plain review shape and hide the constructor that issues the private brand.
    Object.setPrototypeOf(this, Object.prototype)
  }

  static unwrap(changes: Changes, binding: string) {
    if (!changes || typeof changes !== 'object' || !(#binding in changes)) return
    if (changes.#binding === binding) return changes.#data
  }
}

function entriesOf(data: Uint8Array) {
  const wire = new DataView(data.buffer, data.byteOffset, data.length)
  // The base revision belongs to the engine. Only decode the entries for review.
  let offset = 4
  function word() {
    if (offset + 4 > data.length) throw new HostError('unsupported')
    const value = wire.getUint32(offset, true)
    offset += 4
    return value
  }
  function field() {
    const size = word()
    if (size === max) return null
    if (offset + size > data.length) throw new HostError('unsupported')
    offset += size
    return data.slice(offset - size, offset)
  }

  const count = word()
  // A rename can replace every path in the original 16,384-entry volume.
  if (count > 2 * 16384) throw new HostError('limit')
  const entries: Entry[] = []
  for (let i = 0; i < count; i++) {
    const path = field()
    if (!path?.length) throw new HostError('unsupported')
    const before = field()
    const after = field()
    entries.push(Object.freeze({ after, before, path }))
  }
  if (offset !== data.length) throw new HostError('unsupported')
  return Object.freeze(entries)
}

type Parent = {
  access: Access
  binding: string
  module: WebAssembly.Module
}

async function branch(parent: Parent, snapshot: Uint8Array) {
  const { access, binding, module } = parent
  const machine = open(module)
  let base: Uint8Array | undefined = snapshot
  try {
    call(machine, { access, op: op.load, path: '', a: base })
    return {
      view: view(machine, access),
      close() {
        base = undefined
        close(machine)
      },
      async diff() {
        if (!base) throw new HostError('closed')
        const data = record(call(machine, { access, op: op.diff, path: '', a: base }))
        return Object.freeze(new Review(binding, data)) as Changes
      },
    }
  } catch (error) {
    close(machine)
    throw error
  }
}

function forks(machine: Machine, options: { access: Access; module: WebAssembly.Module }) {
  const { binding, stored } = machine
  const { access, module } = options
  function snapshot() {
    return record(call(machine, { access, op: op.snapshot, path: '' }))
  }
  const apply: Owner['apply'] = async (options) => {
    const data = Review.unwrap(options?.changes, binding)
    function publish(retry: Request['retry']) {
      if (!machine.wasm) throw new HostError('closed')
      if (!data) return { status: 'conflict' } as const
      const reply = call(machine, { access, op: op.apply, path: '', a: data, retry })
      if (reply[0] === 1) return { status: 'conflict' } as const
      if (reply[0] !== 0) throw new HostError('unsupported')
      return { status: 'committed' } as const
    }
    return stored ? stored.run(publish, options?.request) : publish(options?.request)
  }
  return {
    apply,
    async fork() {
      const base = stored ? await stored.run(snapshot, undefined) : snapshot()
      const image = stored ? await Wasm.compile('./zembed-fs.wasm') : module
      return branch({ access, binding, module: image }, base)
    },
  }
}

/** Load the independent filesystem module only for a machine that installs it. */
export async function create(
  options: Options & {
    files?: Readonly<Record<string, Bytes>>
    module?: WebAssembly.Module
    claim: boolean
    id: string | undefined
    shell: boolean
    store: Store | undefined
  },
) {
  if (
    options.files !== undefined &&
    (!options.files || typeof options.files !== 'object' || Array.isArray(options.files))
  )
    throw new HostError('unsupported')
  const image = options.store ? './zembed-store.wasm' : './zembed-fs.wasm'
  const module = options.module ?? (await Wasm.compile(options.shell ? './zembed-sh.wasm' : image))
  const machine = open(module)
  const root = encoder.encode('/work')
  const initial = { cwd: root, read: root, write: root }
  try {
    for (const [path, a] of Object.entries(options.files ?? {}))
      call(machine, { access: initial, op: op.seed, path, a })
    const access = narrow(initial, options)
    if (options.store) {
      const stored = await import('./Stored.js')
      machine.input = undefined
      machine.stored = await stored.open(machine.wasm!, {
        access,
        claim: options.claim,
        errors,
        handle: machine.handle,
        id: options.id!,
        store: options.store,
      })
      machine.binding = machine.stored.binding
    }
    call(machine, {
      access: initial,
      op: op.scope,
      path: access.cwd,
      a: access.read,
      b: access.write,
    })
    if (machine.stored) await machine.stored.publish()
    return {
      ...forks(machine, { access, module }),
      async close() {
        if (machine.stored) await machine.stored.close()
        close(machine)
      },
      view: view(machine, access),
    }
  } catch (error) {
    close(machine)
    throw error
  }
}
