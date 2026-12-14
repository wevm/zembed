/** Compare both Python bridges with CPython and cut pending file replies. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import { once } from 'node:events'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import * as readline from 'node:readline'
import * as test from 'node:test'

// Run from the repository root with zig build python wasm-python && node tests/python/run.ts.
const python = process.env.CPYTHON ?? 'python3'
const flags = ['-E', '-S', '-B', '-X', 'utf8']
const version = 'import sys; print(sys.implementation.name, sys.version.split()[0])'
assert.equal(
  child.execFileSync(python, [...flags, '-c', version], { encoding: 'utf8' }),
  'cpython 3.13.5\n',
)

type Target = 'native' | 'wasm'
type Frame =
  | { argv: readonly string[]; fuel?: number; stdin?: string }
  | {
      data?: string
      id: number
      status: 'denied' | 'missing' | 'ok' | 'uncertain'
    }
type Case = {
  args: readonly string[]
  code: number
  exception?: string
  files?: Record<string, string>
  name: string
  requests?: readonly string[]
  rustpython?: boolean
  stdin?: string
}

function worker(target: Target) {
  const options = { killSignal: 'SIGKILL', timeout: 10_000 } as const
  const proc =
    target === 'native'
      ? child.spawn('zig-out/bin/zembed-python', ['--worker'], options)
      : child.spawn(process.execPath, ['tests/python/wasm.ts'], options)
  const closed = once(proc, 'close')
  const lines = readline.createInterface({ input: proc.stdout })[Symbol.asyncIterator]()
  let stderr = ''
  proc.stderr.setEncoding('utf8').on('data', (chunk: string) => {
    stderr += chunk
  })

  return {
    async send(frame: Frame): Promise<unknown> {
      proc.stdin.write(JSON.stringify(frame) + '\n')
      const line = await lines.next()
      assert.ok(!line.done, stderr || 'worker exited before replying')
      return JSON.parse(line.value)
    },
    async stop(crash = false) {
      if (crash) assert.ok(proc.kill('SIGKILL'))
      else proc.stdin.end()
      const exit = await closed
      assert.equal(stderr, '')
      assert.deepEqual(exit, crash ? [null, 'SIGKILL'] : [0, null])
      assert.equal((await lines.next()).done, true, 'unexpected redelivery')
    },
  }
}

function reference(item: Case, embedded?: string) {
  const cwd = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'python-diff-')))
  try {
    for (const [name, data] of Object.entries(item.files ?? {})) {
      fs.writeFileSync(path.join(cwd, name), data)
    }
    const run = child.spawnSync(
      embedded ?? python,
      embedded ? item.args : [...flags, ...item.args],
      {
        cwd,
        encoding: 'utf8',
        input: item.stdin ?? '',
        timeout: 10_000,
      },
    )
    assert.ifError(run.error)
    assert.equal(run.signal, null)
    assert.equal(run.status, item.code, run.stderr)
    // CPython reports absolute module paths and tracebacks. The VM uses relative paths and types.
    const stdout = run.stdout.replaceAll(cwd + path.sep, '')
    const stderr = item.exception ? item.exception + '\n' : run.stderr
    if (item.exception)
      assert.equal(run.stderr.trimEnd().split('\n').at(-1)?.split(':')[0], item.exception)
    const files = Object.fromEntries(
      fs.readdirSync(cwd).map((name) => [name, fs.readFileSync(path.join(cwd, name), 'utf8')]),
    )
    return { files, result: { code: run.status, stderr, stdout } }
  } finally {
    fs.rmSync(cwd, { force: true, recursive: true })
  }
}

const command = `import sys
print(__name__, sys.argv[0], sys.argv[1], input())
sys.stderr.write('note')
sys.exit(7)`
const script = `import sys
print(__name__, __file__, sys.argv[0], sys.argv[1])
sys.stdout.write(sys.stdin.read())`
const lines = `import sys
stream = sys.stdin
print(stream.read(0), sys.stdin.readline(0))
print(stream.read(1), sys.stdin.readline(2), input('rest: '))
for line in stream:
    print('line:', line)
    print('next:', sys.stdin.readline(20))
print(stream.read(), len(stream.readlines()))
try:
    input('end: ')
except EOFError:
    print('eof')`
const text = 'λaβcd\n\nsecond\nlast'
const delayed = `open('log', 'a').write('start')
import cold
import cold
open('result', 'w').write(str(cold.value * 2))
print(open('result').read())`
const cold = `open('log', 'a').write('init')
print(__name__, __file__)
value = int(open('price').read())`
const cases: readonly Case[] = [
  { name: 'command', args: ['-c', command, 'two words'], stdin: 'hello\n', code: 7 },
  {
    name: 'conditional file summary',
    args: [
      '-c',
      `import os
s = ''
for p in ['a', 'missing', 'b']:
    s += open(p).read() if os.path.exists(p) else ''
    s += '|'
open('summary', 'w').write(s)`,
    ],
    files: { a: '11', b: '31' },
    requests: [
      'read a',
      'read a',
      'read missing',
      'read b',
      'read b',
      'write summary',
      'append summary',
    ],
    code: 0,
  },
  {
    name: 'flushed appends',
    args: [
      '-c',
      `f = open('log', 'a')
for s in ['11', '|', '31']:
    f.write(s)
    f.flush()
f.close()`,
    ],
    requests: ['append log', 'append log', 'append log', 'append log'],
    code: 0,
  },
  {
    name: 'implicit stdin',
    args: [],
    code: 0,
    stdin: 'import sys\nprint(sys.argv[0], sys.stdin.read())',
  },
  {
    name: 'explicit stdin',
    args: ['-', 'arg'],
    code: 0,
    stdin: 'import sys\nprint(sys.argv[0], sys.argv[1], sys.stdin.readline())',
  },
  { name: 'command lines', args: ['-c', lines], stdin: text, code: 0, rustpython: true },
  {
    name: 'mixed projections replace str collisions but quote repr keys',
    args: [
      '-c',
      `items = [2, '2', 3, '3']
for key in [str, repr]:
    print({key(x): x for x in items})`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'list comprehension reads the outer iterable and hides new names',
    args: [
      '-c',
      `x = [2, 3]
def outer():
    return x
print([[x * x, outer()] for x in x], x)
print([n for n in x])
try:
    print(n)
except NameError:
    print('local')`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'dict comprehension in a function keeps parameters and replaces duplicate keys',
    args: [
      '-c',
      `def index(x, offset):
    result = {str(x % 2): x + offset for x in x}
    print(x)
    return result
print(index([3, 2, 5], 10), index([], 20))`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'list comprehension filters guard the next clause and the element',
    args: [
      '-c',
      `print([10 * x + 6 // y for x in [0, 2, 3] if x for y in range(6 // x) if y if y < x])
print([1 // x for x in [0] if x])`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'nested comprehensions restore the outer target after each inner list',
    args: [
      '-c',
      `x = 42
print({str(x): [[x for x in range(x)], x] for x in range(3)})
print(x)`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'comprehension exception unwinds both targets and resumes the enclosing loop',
    args: [
      '-c',
      `x = 8
y = 9
for n in [0, 2]:
    try:
        print({str(x + y): 6 // y for x in [1, 2] for y in [1, n]})
    except ZeroDivisionError:
        print('caught', x, y)
    print(n, x, y)`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'comprehensions suspend in the iterable, filter, key and value in order',
    args: [
      '-c',
      `names = [line.strip() for line in open('names') if int(open(line.strip()).read())]
print({open(p + 'key').read(): open(p + 'value').read() for p in names})`,
    ],
    files: {
      a: '1',
      akey: 'x',
      avalue: '11',
      b: '0',
      c: '1',
      ckey: 'y',
      cvalue: '31',
      names: 'a\nb\nc',
    },
    requests: [
      'read names',
      'read a',
      'read b',
      'read c',
      'read akey',
      'read avalue',
      'read ckey',
      'read cvalue',
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'a later target shadows a global before its first binding',
    args: ['-c', 'y=3\nprint([y for x in [1] for y in range(y)])'],
    code: 1,
    exception: 'UnboundLocalError',
    rustpython: true,
  },
  {
    name: 'conditional comprehension preserves key order and Unicode scalars',
    args: [
      '-c',
      `d = {c: c or 'empty' for c in 'πaπβ'} if True else {}
print([[k,d[k]] for k in d], sum([x*x for x in range(-5,8)]))`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'empty displays keep their identity and repeated keys keep their position',
    args: [
      '-c',
      `a = [x for x in []]
print(a is a, a is [x for x in []], [] is [], {} is {})
d = {'a':1, 'b':2, 'a':3}
print([d[k] for k in d])
try:
    print([x for x in [1] if y for y in [2]])
except NameError:
    print('unbound')`,
    ],
    code: 0,
    rustpython: true,
  },
  {
    name: 'invalid comprehension target before effects',
    args: ['-c', "print('bad')\nprint([1 for __debug__ in [2]])"],
    code: 1,
    exception: 'SyntaxError',
    rustpython: true,
  },
  {
    name: 'invalid list comprehension before effects',
    args: ['-c', "open('log', 'w').write('bad')\n[x for x in [1] if]"],
    code: 1,
    exception: 'SyntaxError',
    rustpython: true,
  },
  {
    name: 'invalid dict comprehension before effects',
    args: ['-c', "print('bad')\n{str(x): y for x in [1] for y in}"],
    code: 1,
    exception: 'SyntaxError',
    rustpython: true,
  },
  {
    name: 'JSON lines',
    args: [
      '-c',
      `import sys
import json
s = 0
for line in sys.stdin:
    if line.strip():
        s += json.loads(line)['n']
print(s)`,
    ],
    stdin: '{"n":11}\r\n\n{"n":31}',
    code: 0,
    rustpython: true,
  },
  {
    name: 'text handles and exhausted iterators',
    args: [
      '-c',
      `import sys
f = open('data')
print(next(f), next(sys.stdin))
print(f.readlines(2), sys.stdin.readlines(4))
print(list(f), list(sys.stdin))
print(next(f, 'done'))
try:
    next(sys.stdin)
except StopIteration:
    print('end')`,
    ],
    files: { data: 'a\r\nλ\rb\nlast' },
    stdin: 'a\r\nλ\rb\nlast',
    requests: ['read data'],
    code: 0,
    rustpython: true,
  },
  {
    name: 'bad row preserves following input',
    args: [
      '-c',
      `import sys
s = 0
try:
    for line in sys.stdin:
        s += int(line)
except ValueError:
    print(s, line, input())`,
    ],
    stdin: '11\n-4\nbad\n31',
    code: 0,
    rustpython: true,
  },
  {
    name: 'script lines',
    args: ['lines.py'],
    files: { 'lines.py': lines },
    requests: ['read lines.py'],
    stdin: text,
    code: 0,
  },
  {
    name: 'module lines',
    args: ['-m', 'lines'],
    files: { 'lines.py': lines },
    requests: ['read lines.py'],
    stdin: text,
    code: 0,
  },
  {
    name: 'prompt at eof',
    args: ['-c', "print(input('first: '))\ninput('again: ')"],
    stdin: 'no newline',
    code: 1,
    exception: 'EOFError',
  },
  {
    name: 'stdin remaining lines',
    args: [
      '-c',
      `import sys
print(input())
for line in sys.stdin.readlines():
    print('line:', line)
print(sys.stdin.read(1))`,
    ],
    stdin: text,
    code: 0,
  },
  {
    name: 'file cursors',
    rustpython: true,
    args: [
      '-c',
      `f = open('data')
print(f.readline(0), f.read(0), f.readline(1), f.read(2))
g = open('data')
print(g.readline(), f.readline(20))
for line in f:
    print('line:', line)
    print('next:', f.read(2))
for line in g.readlines():
    print('remaining:', line)
print(f.read(-1), g.readline(), len(f.readlines()))`,
    ],
    files: { data: text },
    requests: ['read data', 'read data'],
    code: 0,
  },
  {
    name: 'script',
    args: ['two words.py', '-x'],
    files: { 'two words.py': script },
    requests: ['read two words.py'],
    stdin: 'λ\n',
    code: 0,
  },
  {
    name: 'module',
    args: ['-m', 'example', 'data'],
    files: { 'example.py': script },
    requests: ['read example.py'],
    stdin: '42',
    code: 0,
  },
  {
    name: 'delayed import once',
    args: ['-c', delayed],
    code: 0,
    files: { 'cold.py': cold, price: '21', result: 'obsolete' },
    requests: [
      'append log',
      'append log',
      'read cold.py',
      'append log',
      'append log',
      'read price',
      'write result',
      'append result',
      'read result',
    ],
  },
  {
    name: 'unbound local',
    args: ['-c', 'x = 5\ndef f():\n    print(x)\n    x = 6\nf()'],
    code: 1,
    exception: 'UnboundLocalError',
  },
  {
    name: 'syntax before output',
    args: ['-c', 'print(1)\nx ='],
    code: 1,
    exception: 'SyntaxError',
  },
  {
    name: 'missing import',
    args: ['-c', 'print(1)\nimport absent_zembed'],
    requests: ['read absent_zembed.py'],
    code: 1,
    exception: 'ModuleNotFoundError',
  },
  {
    name: 'missing file',
    args: ['-c', "print(open('missing').read())"],
    requests: ['read missing'],
    code: 1,
    exception: 'FileNotFoundError',
  },
  {
    name: 'failure after write',
    args: [
      '-c',
      `if input() == 'fail':
    open('log', 'a').write('attempt')
    print('before')
    print(1 // 0)
else:
    print('wrong branch')
print('after')`,
    ],
    stdin: 'fail\n',
    requests: ['append log', 'append log'],
    code: 1,
    exception: 'ZeroDivisionError',
  },
  {
    name: 'caught error',
    args: [
      '-c',
      `try:
    print(1 // 0)
except ZeroDivisionError:
    print('caught')
print('after')`,
    ],
    code: 0,
  },
]

async function compare(host: ReturnType<typeof worker>, item: Case) {
  const expected = reference(item)
  if (item.rustpython && process.env.RUSTPYTHON)
    assert.deepEqual(reference(item, process.env.RUSTPYTHON), expected)
  for (const alias of ['python', 'python3']) {
    const files = { ...item.files }
    let event = await host.send({ argv: [alias, ...item.args], stdin: item.stdin ?? '' })
    let id = 0
    for (const request of item.requests ?? []) {
      id++
      assert.ok(event && typeof event === 'object' && 'data' in event, JSON.stringify(event))
      const { data } = event
      assert.ok(typeof data === 'string')
      const kind = request.split(' ')[0]!
      const name = request.slice(kind.length + 1)
      assert.deepEqual(event, { data, id, kind, path: name })
      if (kind === 'read') assert.equal(data, '')
      else files[name] = (kind === 'append' ? (files[name] ?? '') : '') + data
      // A reply from the previous wait cannot consume the pending continuation.
      assert.equal(await host.send({ id: id - 1, status: 'denied' }), null)
      event = await host.send({
        id,
        status: files[name] === undefined ? 'missing' : 'ok',
        data: kind === 'read' ? (files[name] ?? '') : '',
      })
    }
    assert.deepEqual({ files, result: event }, expected)
    if (id) assert.equal(await host.send({ id, status: 'ok' }), null)
  }
}

const effect = `print('before')
try:
    open('log', 'a').write('once')
except Exception:
    print('caught')
print('after')`

async function pending(host: ReturnType<typeof worker>) {
  const start = await host.send({ argv: ['python', '-c', effect] })
  assert.deepEqual(start, { data: '', id: 1, kind: 'append', path: 'log' })
  // Truncation to u32 would acknowledge request one.
  assert.equal(await host.send({ id: 2 ** 32 + 1, status: 'ok' }), null)
  assert.equal(await host.send({ id: 2, status: 'ok' }), null)
  const write = await host.send({ id: 1, status: 'ok' })
  assert.ok(write && typeof write === 'object' && 'data' in write)
  assert.deepEqual(write, { data: 'once', id: 2, kind: 'append', path: 'log' })
  return write.data
}

for (const target of ['native', 'wasm'] as const) {
  for (const item of cases) {
    test.test(`${target}: ${item.name}`, async (t) => {
      const host = worker(target)
      t.after(() => host.stop())
      await compare(host, item)
    })
  }

  test.test(`${target}: mixed projection and string fold stop at the last fuel unit`, async (t) => {
    const host = worker(target)
    t.after(() => host.stop())
    const programs = [
      // Two digits leave enough fuel to batch the second item even one unit short.
      // Setup, projections, decimal bytes, probes and insertion, formatting, final steps.
      {
        source: "print({str(x):x for x in [22,'22']})",
        cost: 7 + 2 * 8 + 2 + 9 + 16 + 5,
        stdout: "{'22': '22'}\n",
      },
      // Six setup steps, two eleven-step folds, ten copied bytes and six final steps.
      {
        source: "s=''\nfor k in ['a','b']:\n    s+=k\n    s+='|'\nprint(s)",
        cost: 44,
        stdout: 'a|b|\n',
      },
    ]
    for (const { source, cost, stdout } of programs) {
      const argv = ['python3', '-c', source]
      const fuel = Buffer.byteLength(source) + cost
      assert.deepEqual(await host.send({ argv, fuel: fuel - 1 }), {
        code: 1,
        stderr: 'LimitExceeded\n',
        stdout,
      })
      assert.deepEqual(await host.send({ argv, fuel }), { code: 0, stderr: '', stdout })
    }
  })

  test.test(`${target}: denial and uncertainty take different branches`, async (t) => {
    const host = worker(target)
    t.after(() => host.stop())
    await pending(host)
    assert.deepEqual(await host.send({ id: 2, status: 'denied' }), {
      code: 0,
      stderr: '',
      stdout: 'before\ncaught\nafter\n',
    })
    await pending(host)
    assert.deepEqual(await host.send({ id: 2, status: 'uncertain' }), {
      code: 1,
      stderr: 'Uncertain\n',
      stdout: 'before\n',
    })
    assert.equal(await host.send({ id: 2, status: 'ok' }), null)
  })

  for (const applied of [false, true]) {
    test.test(`${target}: loss with append applied=${applied}`, async (t) => {
      const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'python-loss-'))
      t.after(() => fs.rmSync(cwd, { force: true, recursive: true }))
      const log = path.join(cwd, 'log')
      fs.writeFileSync(log, 'seed')
      const lost = worker(target)
      try {
        const bytes = await pending(lost)
        if (applied) fs.appendFileSync(log, bytes)
      } finally {
        await lost.stop(true)
      }
      // No durable restore. An orphan reply must not resume the script in a fresh VM.
      const fresh = worker(target)
      t.after(() => fresh.stop())
      assert.equal(await fresh.send({ id: 2, status: 'ok' }), null)
      const argv = ['python3', '-c', "print(open('log').read())"]
      assert.deepEqual(await fresh.send({ argv }), { data: '', id: 1, kind: 'read', path: 'log' })
      const data = fs.readFileSync(log, 'utf8')
      assert.deepEqual(await fresh.send({ data, id: 1, status: 'ok' }), {
        code: 0,
        stderr: '',
        stdout: applied ? 'seedonce\n' : 'seed\n',
      })
    })
  }
}
