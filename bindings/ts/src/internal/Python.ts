/** Drive Python with private files and an optional shell-owned mount route. @module */
import type { Files } from '../Files.js'
import { HostError, type PythonInput, type PythonResult, type View } from '../Os.js'
import * as Wasm from './Wasm.js'

const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })
const encoder = new TextEncoder()
const inputBytes = 256 << 10

type Access = {
  allowed: boolean
  files: Pick<Files, 'appendFile' | 'readFile' | 'writeFile'> | undefined
  fuel: number
  memoryBytes: number
  signal: AbortSignal
}
type Exports = {
  memory: WebAssembly.Memory
  py_input(): number
  py_output(): number
  py_resume(length: number): number
  py_start(length: number): number
}
type Request = {
  data: string
  id: number
  kind: 'append' | 'read' | 'write'
  path: string
}

/** Only a shell invocation supplies a route for absolute mount paths. */
export type Mounted = (request: Request) => Promise<Uint8Array | 'denied' | 'missing'>

/** Bind one command to the current shell continuation. */
export type ShellCommand = (options: {
  /** Python command name and arguments. */
  argv: readonly string[]
  /** Budget reserved by the shell. */
  fuel: number
  /** Shell-owned route for this call only. */
  mounted: Mounted
}) => Promise<PythonResult>

async function mountedReply(route: Mounted, request: Request) {
  const { id } = request
  const result = await route(request)
  if (typeof result === 'string') return { id, status: result, data: '' }
  if (result.length > inputBytes) throw new HostError('limit')
  try {
    return { id, status: 'ok', data: decoder.decode(result) }
  } catch {
    return { id, status: 'uncertain', data: '' }
  }
}

function output(wasm: Exports, length: number): PythonResult | Request {
  if (!length) throw new HostError('limit')
  const offset = wasm.py_output() >>> 0
  const bytes = new Uint8Array(wasm.memory.buffer, offset, length)
  const value: unknown = JSON.parse(decoder.decode(bytes))
  if (!value || typeof value !== 'object') throw new HostError('unsupported')
  if (
    'code' in value &&
    typeof value.code === 'number' &&
    Number.isSafeInteger(value.code) &&
    'stdout' in value &&
    typeof value.stdout === 'string' &&
    'stderr' in value &&
    typeof value.stderr === 'string'
  )
    return { code: value.code, stderr: value.stderr, stdout: value.stdout }
  if (
    'id' in value &&
    typeof value.id === 'number' &&
    Number.isSafeInteger(value.id) &&
    'kind' in value &&
    (value.kind === 'read' || value.kind === 'write' || value.kind === 'append') &&
    'path' in value &&
    typeof value.path === 'string' &&
    'data' in value &&
    typeof value.data === 'string'
  )
    return { data: value.data, id: value.id, kind: value.kind, path: value.path }
  throw new HostError('unsupported')
}

async function reply(files: Access['files'], request: Request) {
  const { data, id, kind, path } = request
  if (!files) return { id, status: 'denied', data: '' }
  try {
    if (kind === 'read') {
      const bytes = await files.readFile({ path, range: { length: inputBytes + 1, offset: 0n } })
      if (bytes.length > inputBytes) throw new HostError('limit')
      return { id, status: 'ok', data: decoder.decode(bytes) }
    }
    if (kind === 'append') await files.appendFile({ data, path })
    else {
      // Create refuses an existing file without mutation. Overwrite needs no read grant.
      const result = await files.writeFile({ data, mode: 'create', path })
      if (result.status === 'conflict') {
        const replaced = await files.writeFile({ data, mode: 'replace', path })
        if (replaced.status !== 'committed') return { id, status: 'uncertain', data: '' }
      }
    }
    return { id, status: 'ok', data: '' }
  } catch (error) {
    if (!(error instanceof HostError)) return { id, status: 'uncertain', data: '' }
    if (error.code === 'closed' || error.code === 'limit') throw error
    if (error.code === 'not-found') return { id, status: 'missing', data: '' }
    if (error.code === 'denied' || error.code === 'invalid-path')
      return { id, status: 'denied', data: '' }
    return { id, status: 'uncertain', data: '' }
  }
}

function strings(input: readonly string[]) {
  if (!Array.isArray(input)) throw new HostError('unsupported')
  if (input.length > inputBytes) throw new HostError('limit')
  const values: string[] = []
  let remaining = inputBytes
  for (let index = 0; index < input.length; index++) {
    const value: unknown = input[index]
    if (typeof value !== 'string' || !value.isWellFormed()) throw new HostError('unsupported')
    remaining -= value.length + 3
    if (remaining < 0) throw new HostError('limit')
    values.push(value)
  }
  return values
}

/** Share compiled code across calls, never interpreter memory or file authority. */
export async function create(image?: WebAssembly.Module) {
  const module = image ?? (await Wasm.compile('./zembed-python.wasm'))
  return function bind(access: Access) {
    async function run(
      command: { argv: readonly string[]; mounted?: Mounted },
      options: PythonInput,
    ) {
      const { argv, mounted } = command
      if (access.signal.aborted) throw new HostError('closed')
      if (!access.allowed) throw new HostError('denied')
      // The bundled interpreter starts with 5,046,272 bytes of linear memory.
      if (access.memoryBytes < 5 << 20) throw new HostError('limit')
      const { fuel = Math.min(10_000_000, access.fuel), packages = [], stdin = '' } = options
      if (!Number.isSafeInteger(fuel) || fuel < 1 || fuel > access.fuel)
        throw new HostError('limit')
      if (argv[0] !== 'python' && argv[0] !== 'python3') throw new HostError('unsupported')
      if (typeof stdin !== 'string' || !stdin.isWellFormed()) throw new HostError('unsupported')
      if (stdin.length > inputBytes) throw new HostError('limit')

      let input = JSON.stringify({ argv, stdin, fuel, packages: strings(packages) })
      if (input.length > inputBytes) throw new HostError('limit')
      const instance = await WebAssembly.instantiate(module)
      const wasm = instance.exports as unknown as Exports
      let step = wasm.py_start
      // Each file operation costs guest fuel. Never restart code after an effect.
      for (let count = 0; count <= fuel; count++) {
        if (access.signal.aborted) throw new HostError('closed')
        const offset = wasm.py_input() >>> 0
        const bytes = new Uint8Array(wasm.memory.buffer, offset, inputBytes)
        const { read, written } = encoder.encodeInto(input, bytes)
        if (read !== input.length) throw new HostError('limit')
        const event = output(wasm, step(written))
        if ('code' in event) return event
        const live = mounted && (event.path === '/w' || event.path.startsWith('/w/'))
        input = JSON.stringify(
          live ? await mountedReply(mounted, event) : await reply(access.files, event),
        )
        step = wasm.py_resume
      }
      throw new HostError('limit')
    }
    const direct: View<'py'>['py'] = {
      async command(options) {
        if (
          !options ||
          Object.keys(options).some((key) => !['argv', 'fuel', 'packages', 'stdin'].includes(key))
        )
          throw new HostError('unsupported')
        return run({ argv: strings(options.argv) }, options)
      },
      async exec(options) {
        if (
          !options ||
          Object.keys(options).some(
            (key) => !['args', 'fuel', 'packages', 'source', 'stdin'].includes(key),
          )
        )
          throw new HostError('unsupported')
        const { args = [], source } = options
        if (typeof source !== 'string' || !source.isWellFormed()) throw new HostError('unsupported')
        if (source.length > inputBytes) throw new HostError('limit')
        return run({ argv: ['python3', '-c', source, ...strings(args)] }, options)
      },
    }
    const shell: ShellCommand = (options) =>
      run({ argv: strings(options.argv), mounted: options.mounted }, options)
    return { direct, shell }
  }
}
