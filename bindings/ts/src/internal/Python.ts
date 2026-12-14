/** Drive the standalone Python interpreter through the current view's private volume. @module */
import type { Files } from '../Files.js'
import { HostError, type PythonInput, type PythonResult, type View } from '../Os.js'
import * as Wasm from './Wasm.js'

const decoder = new TextDecoder('utf-8', { fatal: true, ignoreBOM: true })
const encoder = new TextEncoder()
const inputBytes = 256 << 10

type Access = {
  allowed: boolean
  files: Files | undefined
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

async function reply(files: Files | undefined, request: Request) {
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
  return function bind(access: Access): View<'py'>['py'] {
    async function run(argv: readonly string[], options: PythonInput) {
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
        input = JSON.stringify(await reply(access.files, event))
        step = wasm.py_resume
      }
      throw new HostError('limit')
    }
    return {
      async command(options) {
        if (
          !options ||
          Object.keys(options).some((key) => !['argv', 'fuel', 'packages', 'stdin'].includes(key))
        )
          throw new HostError('unsupported')
        return run(strings(options.argv), options)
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
        return run(['python3', '-c', source, ...strings(args)], options)
      },
    }
  }
}
