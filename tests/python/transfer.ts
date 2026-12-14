/** Compare fresh Wasm instances with CPython across writer and owner deaths. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import * as test from 'node:test'

type Bridge = {
  advance(len: number, ticket: number, answer: number): number
  buffer(): number
  id(len: number): number
  image(): number
  inspect(len: number): number
  memory: WebAssembly.Memory
  start(len: number): number
}

const source = `with open('log', 'a') as f:
    p = f.write('prefix:')
    n = f.write('ø!')
with open('log') as g:
    alias = g
    s = alias.read()
    print(p, n, s, g.read())`
const wasm = path.resolve(process.argv[2]!)
const cuts = ['pending', 'dispatched', 'receipt', 'delivered'] as const
const markers: Readonly<Record<string, string>> = { authorized: 'dispatched', checkpoint: 'receipt' }
// Opening for append and writing the prefix consume the first two tickets.
const target = 3

// Only the second nonempty append can lose its owner. The first exposes prefix replay.
function append(data: Buffer, cut: string) {
  fs.appendFileSync('journal', 'dispatched\n', { flush: true })
  if (cut === 'authorized') process.kill(process.pid, 'SIGKILL')
  if (cut === 'writer') {
    const writer = child.spawnSync(
      process.execPath,
      [
        '-e',
        `
        require('node:fs').appendFileSync('log', require('node:fs').readFileSync(0))
        process.kill(process.pid, 'SIGKILL')`,
      ],
      { input: data, timeout: 5000 },
    )
    assert.equal(writer.signal, 'SIGKILL')
    return -2
  }
  fs.appendFileSync('log', data, { flush: true })
  if (cut === 'dispatched') process.kill(process.pid, 'SIGKILL')
  fs.appendFileSync('journal', 'receipt\n', { flush: true })
  if (cut === 'receipt') process.kill(process.pid, 'SIGKILL')
  return 0
}

function run(cut: string) {
  const module = new WebAssembly.Module(fs.readFileSync(wasm))
  const resume = cut === 'resume'
  let image = resume ? fs.readFileSync('image') : Buffer.alloc(0)
  const journal = resume ? fs.readFileSync('journal', 'utf8').trim().split('\n') : []
  for (let step = 0; step < 100; step++) {
    const vm = new WebAssembly.Instance(module).exports as unknown as Bridge
    const memory = () => Buffer.from(vm.memory.buffer)
    image.copy(memory(), vm.image())
    const kind = image.length ? vm.inspect(image.length) : 0
    const restoring = resume && step === 0
    const phase = restoring ? journal.at(-1) : undefined
    // The checkpoint can commit before the host marks the receipt delivered.
    if (restoring && kind === 0) assert.ok(phase === 'receipt' || phase === 'delivered')
    if (restoring && kind !== 0) {
      assert.notEqual(phase, 'delivered')
      assert.equal(kind, 2 + Buffer.byteLength('ø!'))
    }
    if (kind < 0) return memory().toString('utf8', vm.buffer(), vm.buffer() - kind - 1)

    const ticket = kind ? vm.id(image.length) : 0
    if (restoring && kind) assert.equal(ticket, Number(journal[0]))
    let answer = -1
    if (kind === 1) answer = fs.readFileSync('log').copy(memory(), vm.buffer())
    if (kind >= 2) {
      const data = memory().subarray(vm.buffer(), vm.buffer() + kind - 2)
      if (ticket === target) {
        assert.equal(data.toString(), 'ø!')
        assert.equal(vm.advance(image.length, 0, -1), 0)
        if (!restoring) {
          fs.writeFileSync('image', image, { flush: true })
          fs.writeFileSync('journal', `${ticket}\npending\n`, { flush: true })
          if (cut === 'pending') process.kill(process.pid, 'SIGKILL')
        }
        if (phase === 'dispatched') answer = -2
        else if (phase === 'receipt') answer = 0
        else answer = append(data, cut)
      } else {
        fs.appendFileSync('log', data, { flush: true })
        answer = 0
      }
    }
    const len = image.length
      ? vm.advance(image.length, restoring && kind ? Number(journal[0]) : ticket, answer)
      : vm.start(memory().write(source, vm.buffer()))
    assert.ok(len > 0, `checkpoint ${step}`)
    image = Buffer.from(memory().subarray(vm.image(), vm.image() + len))
    if ((cut === 'delivered' || cut === 'checkpoint') && ticket === target) {
      fs.writeFileSync('image', image, { flush: true })
      if (cut === 'delivered') fs.appendFileSync('journal', 'delivered\n', { flush: true })
      process.kill(process.pid, 'SIGKILL')
    }
  }
  throw new Error('Step budget exhausted.')
}

function owner(cwd: string, mode: string) {
  const result = child.spawnSync(process.execPath, [process.argv[1]!, wasm, mode], {
    cwd,
    encoding: 'utf8',
    timeout: 10000,
  })
  if (result.error) throw result.error
  assert.equal(result.stderr, '')
  return result
}

function compare() {
  const cwd = fs.mkdtempSync(path.join(os.tmpdir(), 'py-transfer-'))
  const file = path.join(cwd, 'log')
  try {
    fs.writeFileSync(file, 'prior:')
    const expected = child.execFileSync(
      process.env.CPYTHON ?? 'python3',
      ['-I', '-S', '-c', source],
      {
        cwd,
        encoding: 'utf8',
        timeout: 5000,
      },
    )
    assert.equal(expected, '7 2 prior:prefix:ø! \n')
    const complete = fs.readFileSync(file, 'utf8')
    for (const cut of ['control', 'writer', 'authorized', 'checkpoint', ...cuts]) {
      fs.writeFileSync(file, 'prior:')
      let result = owner(cwd, cut)
      if (cut !== 'control' && cut !== 'writer') {
        assert.equal(result.signal, 'SIGKILL', cut)
        assert.equal(result.stdout, '')
        const untouched = cut === 'pending' || cut === 'authorized'
        assert.equal(fs.readFileSync(file, 'utf8'), untouched ? 'prior:prefix:' : complete)
        const entries = fs.readFileSync(path.join(cwd, 'journal'), 'utf8').trim().split('\n')
        const last = markers[cut] ?? cut
        const count = cuts.findIndex((phase) => phase === last) + 1
        assert.deepEqual(entries, [String(target), ...cuts.slice(0, count)])
        result = owner(cwd, 'resume')
      }
      assert.equal(result.status, 0, cut)
      const lost = cut === 'writer' || cut === 'dispatched' || cut === 'authorized'
      assert.equal(result.stdout, lost ? 'Uncertain\n' : expected, cut)
      const final = cut === 'authorized' ? 'prior:prefix:' : complete
      assert.equal(fs.readFileSync(file, 'utf8'), final, cut)
    }
  } finally {
    fs.rmSync(cwd, { recursive: true })
  }
}

if (process.argv[3]) process.stdout.write(run(process.argv[3]))
else test.test('resume an append after writer or checkpoint owner death', compare)
