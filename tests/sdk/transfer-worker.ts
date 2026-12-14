/** @module Run the same private shell and Python programs on the Wasm SDK. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import { Os } from '../../bindings/ts/dist/lite/index.js'
import * as programs from '../../bindings/ts/dist/programs/index.js'

const [mode, prior] = process.argv.slice(2)
assert.ok(mode === 'calculate' || ((mode === 'peer' || mode === 'read') && prior !== undefined))
const files = prior === undefined ? {} : { '/work/log': prior }
if (mode === 'calculate') {
  await using os = await Os.create({
    files: { ...files, '/work/input.json': '[31,11]' },
    programs: [programs.fs(), programs.sh(), programs.python()],
  })
  const worker = os.scope({ programs: ['fs', 'sh', 'jq', 'sort', 'py'] })
  const shell = fs.readFileSync(new URL('transfer.sh', import.meta.url), 'utf8').trimEnd()
  const sorted = await worker.sh.exec({ source: shell })
  assert.deepEqual(sorted, { exitCode: 0, stderr: new Uint8Array(), stdout: new Uint8Array() })
  assert.equal((await worker.fs.readText({ path: 'numbers' })).text, '11\n31\n')
  const source = fs.readFileSync(new URL('transfer.py', import.meta.url), 'utf8')
  assert.deepEqual(await worker.py.exec({ source }), { code: 0, stderr: '', stdout: '' })
  await receipt(os)
} else {
  await using os = await Os.create({ files, programs: [programs.fs(), programs.sh()] })
  if (mode === 'peer') {
    const commit = await os.fs.appendFile({ path: 'log', data: 'B' })
    assert.equal(commit.status, 'committed')
  }
  await receipt(os)
}

async function receipt(os: Os.View<'fs' | 'sh'>) {
  const reader = os.scope({ permissions: { read: ['/work'] }, programs: ['fs', 'sh', 'cat'] })
  const result = await reader.sh.exec({ source: 'cat log' })
  assert.equal(result.exitCode, 0)
  assert.deepEqual(result.stderr, new Uint8Array())
  process.stdout.write(result.stdout)
}
