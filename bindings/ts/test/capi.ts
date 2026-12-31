/**
 * Runs the C API bridge's cases on a wasm core module that links the test extension of
 * `tests/python/capi/ext`, through the TypeScript SDK's sources. Each case's expected output
 * is what CPython 3.15 printed. `repo run test:capi` builds CORE with that extension and runs
 * `node --import ./scripts/resolve.ts test/capi.ts CORE CASES SRC`. A copy of SRC holds CORE
 * as its Python module, so the modules `pnpm build:wasm` staged stay as they were.
 * @module
 */
import * as Fs from 'node:fs/promises'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Url from 'node:url'

/** One script, its stdin and the output it must print. */
type Case = {
  /** The case's name. */
  name: string
  /** The script. */
  source: string
  /** The bytes `sys.stdin` and C's stdin read. */
  stdin: string
  /** The standard error the run must print. */
  stderr: string
  /** The standard output the run must print. */
  stdout: string
}

const [core, cases, source] = process.argv.slice(2)
if (!core || !cases || !source) throw new Error('usage: capi.ts CORE CASES SRC')

const copy = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zembed-capi-'))
await Fs.cp(source, copy, { filter: (from) => !from.endsWith('.wasm'), recursive: true })
await Fs.copyFile(core, Path.join(copy, 'internal', 'zembed-core-py.wasm'))
// The SDK loads its module beside its own source, so the copy is a module boundary.
const zembed: typeof import('../src/index.js') = await import(
  Url.pathToFileURL(Path.join(copy, 'index.ts')).href
)
const tools: typeof import('../src/tools/index.js') = await import(
  Url.pathToFileURL(Path.join(copy, 'tools', 'index.ts')).href
)

// A C `long` holds 32 bits on wasm32, so these cases' overflow bounds are CPython's on a
// 32-bit platform: `LONG_MAX` 2147483647 and `ULONG_MAX` 4294967295.
const wasm32 = new Set(['derived'])
const recorded: Case[] = []
for (const name of (await Fs.readdir(cases)).filter((file) => file.endsWith('.py')).sort()) {
  const stem = name.slice(0, -3)
  const out = `${stem}.${wasm32.has(stem) ? 'wasm32.' : ''}out`
  recorded.push({
    name: stem,
    source: await Fs.readFile(Path.join(cases, name), 'utf8'),
    stderr: '',
    stdin: '',
    stdout: await Fs.readFile(Path.join(cases, out), 'utf8'),
  })
}

// CPython reads the same streams, so these expectations are the bytes each call moves.
const streams: Case = {
  name: 'streams',
  source: [
    'import _capi_test as t',
    'print(t.c_read_stdin(4), t.c_read_stdin(100))',
    't.c_warn("once")',
  ].join('\n'),
  stderr: 'C warns once\n',
  stdin: 'abcdefg\n',
  stdout: "b'abcd' b'efg\\n'\n",
}

// CPython ends the process on abort(). The C runtime's contract (zembed_rt.h) raises
// SystemError at the C call that aborted, and the extension keeps working after it.
const aborted = 'SystemError abort() called from C or C++ code\n'
const abort: Case = {
  name: 'abort',
  source: [
    'import _capi_test as t',
    'nested = lambda: t.call_with(lambda _: t.c_abort(), 0)',
    'after = lambda: t.c_abort_after(t.c_abort)',
    'for call in [t.c_abort, nested, after, t.c_abort]:',
    '    try:',
    '        call()',
    '    except SystemError as e:',
    '        print(type(e).__name__, e)',
    'print(t.version(), t.call_with(lambda _: t.version(), 0))',
  ].join('\n'),
  stderr: '',
  stdin: '',
  stdout: `${aborted.repeat(4)}capi-test 1 capi-test 1\n`,
}

let failed = 0
for (const item of [...recorded, streams, abort]) {
  const box = await zembed.Runtime.create({ tools: [tools.fs(), tools.python()] })
  // A trap leaves the module unusable, so a run that throws keeps its runtime open.
  const result = await box.py.exec(item.source, { stdin: item.stdin }).then(
    async (value) => {
      await box[Symbol.asyncDispose]()
      return value
    },
    (error: unknown) => ({ exitCode: -1, stderr: String(error), stdout: '' }),
  )
  const expected = { exitCode: 0, stderr: item.stderr, stdout: item.stdout }
  const same =
    result.exitCode === expected.exitCode &&
    result.stderr === expected.stderr &&
    result.stdout === expected.stdout
  process.stdout.write(`${same ? 'pass' : 'FAIL'} ${item.name}\n`)
  if (same) continue
  failed++
  process.stdout.write(`expected ${JSON.stringify(expected)}\nfound ${JSON.stringify(result)}\n`)
}
await Fs.rm(copy, { force: true, recursive: true })
if (failed) process.exit(1)
