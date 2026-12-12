/** @module Exchange synchronous cell snapshots between native and WASI processes. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as wasi from 'node:wasi'

// Each WASI invocation owns its memory and exits before the other host starts.
const [, script, native, wasm, command] = process.argv
if (command) {
  const host = new wasi.WASI({ args: [wasm, command], version: 'preview1' })
  const module = new WebAssembly.Module(fs.readFileSync(wasm))
  process.exitCode = host.start(new WebAssembly.Instance(module, host.getImportObject()))
} else {
  const run = (program, options) => {
    const [file, ...args] = program
    return child.execFileSync(file, [...args, options.command], {
      input: options.input,
      maxBuffer: 8 << 20,
      timeout: 20_000,
    })
  }

  const local = [native]
  const portable = [process.execPath, '--no-warnings', script, native, wasm]
  const reference = run(local, { command: 'run' }).toString()
  assert.ok(reference.length > 0)
  assert.equal(run(portable, { command: 'run' }).toString(), reference)

  for (const [from, to] of [[local, portable], [portable, local]]) {
    const roots = run(from, { command: 'roots' })
    assert.ok(roots.length < 384 * 1024, `dead buffer survived: ${roots.length} bytes`)
    for (let branch = 0; branch < 2; branch++) {
      const report = JSON.parse(run(to, { command: 'restore-roots', input: roots }).toString())
      const last = Math.imul(65536, 2654435761) >>> 0
      assert.deepEqual(report, {
        calls: [],
        output: [{ text: `2246822519:2654435761:${last}:12`, type: 'text' }],
      })
    }
    for (const command of ['pause', 'capture', 'exchange', 'aggregate', 'wait']) {
      const input = run(from, { command })
      assert.ok(input.length > 0)
      const branches = run(to, { command: 'resume', input })
      assert.equal(branches.toString(), reference.repeat(2))
    }
  }
  process.stdout.write(`Native to WASI and WASI to native, two branches each: ${reference}`)
}
