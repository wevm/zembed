/** Compare fresh Wasm instances with CPython and lose a real append receipt. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import * as test from 'node:test'

type Bridge = {
  advance(len: number, answer: number): number
  buffer(): number
  image(): number
  inspect(len: number): number
  memory: WebAssembly.Memory
  start(len: number): number
}

const source = `with open('log', 'a') as f:
    n = f.write('ø!')
with open('log') as g:
    alias = g
    s = alias.read()
    print(n, s, g.read())`
const module = new WebAssembly.Module(fs.readFileSync(process.argv[2]!))

function run(file: string, cut: boolean) {
  let image = Buffer.alloc(0)
  for (let step = 0; step < 100; step++) {
    const vm = new WebAssembly.Instance(module).exports as unknown as Bridge
    const memory = () => Buffer.from(vm.memory.buffer)
    image.copy(memory(), vm.image())
    const kind = step ? vm.inspect(image.length) : 0
    if (kind < 0) return memory().toString('utf8', vm.buffer(), vm.buffer() - kind - 1)

    let answer = -1
    if (kind === 1) answer = fs.readFileSync(file).copy(memory(), vm.buffer())
    if (kind >= 2) {
      const data = memory().subarray(vm.buffer(), vm.buffer() + kind - 2)
      if (cut && data.length) {
        // Kill the writer after the append but before it can report success.
        const writer = child.spawnSync(
          process.execPath,
          [
            '-e',
            `
          require('node:fs').appendFileSync(process.argv[1], require('node:fs').readFileSync(0))
          process.kill(process.pid, 'SIGKILL')`,
            file,
          ],
          { input: data, timeout: 5000 },
        )
        assert.equal(writer.signal, 'SIGKILL')
        assert.equal(vm.advance(image.length, -1), 0)
        answer = -2
      } else {
        fs.appendFileSync(file, data)
        answer = 0
      }
    }
    const len = step
      ? vm.advance(image.length, answer)
      : vm.start(memory().write(source, vm.buffer()))
    assert.ok(len > 0, `checkpoint ${step}`)
    image = Buffer.from(memory().subarray(vm.image(), vm.image() + len))
  }
  throw new Error('Step budget exhausted.')
}

test.test('a cut append stops before a second write', () => {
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
    assert.equal(expected, '2 prior:ø! \n')
    for (const cut of [false, true]) {
      fs.writeFileSync(file, 'prior:')
      assert.equal(run(file, cut), cut ? 'Uncertain\n' : expected)
      assert.equal(fs.readFileSync(file, 'utf8'), 'prior:ø!')
    }
  } finally {
    fs.rmSync(cwd, { recursive: true })
  }
})
