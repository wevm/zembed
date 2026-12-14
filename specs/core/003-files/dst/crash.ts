/**
 * Check volatile owner isolation across process death, not recovery from a store.
 * Run from the repository root:
 * node --import ./bindings/ts/scripts/resolve.ts specs/core/003-files/dst/crash.ts
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as host from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { Os } from '../../../../bindings/ts/src/lite/index.js'
import { fs } from '../../../../bindings/ts/src/programs/index.js'

const files = { '/work/a': 'one\n', '/work/b': 'two\n' }
const patch =
  '--- a/a\n+++ b/a\n@@ -1 +1 @@\n-one\n+1\n' +
  '--- a/b\n+++ b/b\n@@ -1 +1 @@\n-two\n+2\n'

async function cut(phase: string) {
  await using owner = await Os.create({ files, programs: [fs()] })
  const a = await owner.fs.readText({ path: 'a' })
  const b = await owner.fs.readText({ path: 'b' })
  assert.equal(a.text, 'one\n')
  assert.equal(b.text, 'two\n')
  const change = { ifVersion: a.file.version, patch, path: '/work' }
  if (phase === 'after') {
    // A stale second section must not publish the first or consume its version.
    assert.deepEqual(await owner.fs.applyPatch({ ...change, patch: patch.replace('two', 'bad') }), {
      status: 'no-match',
    })
    assert.deepEqual(await owner.fs.readText({ path: 'a' }), a)
    assert.deepEqual(await owner.fs.readText({ path: 'b' }), b)
    const result = await owner.fs.applyPatch(change)
    const first = await owner.fs.readText({ path: 'a' })
    const second = await owner.fs.readText({ path: 'b' })
    assert.equal(first.text, '1\n')
    assert.equal(second.text, '2\n')
    assert.equal(first.file.version, second.file.version)
    assert.notEqual(first.file.version, change.ifVersion)
    assert.deepEqual(result, {
      paths: ['/work/a', '/work/b'],
      status: 'committed',
      version: first.file.version,
    })
  } else assert.equal(phase, 'before')

  // Publish the checkpoint before death without giving the owner a chance to close.
  host.writeSync(1, `${phase} ${change.ifVersion}`)
  process.kill(process.pid, 'SIGKILL')
}

async function reopen(ifVersion: string) {
  await using empty = await Os.create({ programs: [fs()] })
  assert.deepEqual(await empty.fs.glob({ path: '/work', pattern: '**/*' }), {
    paths: [],
    truncated: false,
  })
  await using fresh = await Os.create({ files, programs: [fs()] })
  // Identical seeds reach the same revision but cannot authorize the old observation.
  assert.deepEqual(await fresh.fs.applyPatch({ ifVersion, patch, path: '/work' }), {
    status: 'conflict',
  })
  assert.equal((await fresh.fs.readText({ path: 'a' })).text, 'one\n')
  assert.equal((await fresh.fs.readText({ path: 'b' })).text, 'two\n')
}

function run(phase: string) {
  const cwd = host.mkdtempSync(path.join(os.tmpdir(), 'zembed-crash-'))
  try {
    for (const name of ['a', 'b']) host.writeFileSync(path.join(cwd, name), `host-${name}`)
    const args = [
      '--import',
      new URL('../../../../bindings/ts/scripts/resolve.ts', import.meta.url).href,
      import.meta.filename,
    ]
    const options = { cwd, encoding: 'utf8', killSignal: 'SIGKILL', timeout: 10_000 } as const
    const checkHost = () => {
      assert.deepEqual(host.readdirSync(cwd).sort(), ['a', 'b'])
      for (const name of ['a', 'b'])
        assert.equal(host.readFileSync(path.join(cwd, name), 'utf8'), `host-${name}`)
    }
    const killed = child.spawnSync(process.execPath, [...args, phase], options)
    assert.ifError(killed.error)
    assert.equal(killed.signal, 'SIGKILL', killed.stderr)
    assert.equal(killed.status, null)
    const [checkpoint, version] = killed.stdout.split(' ')
    assert.equal(checkpoint, phase)
    assert.ok(version)
    checkHost()

    const opened = child.spawnSync(process.execPath, [...args, 'reopen', version], options)
    assert.ifError(opened.error)
    assert.equal(opened.status, 0, opened.stderr)
    checkHost()
    process.stdout.write(`${phase}: SIGKILL, host unchanged, fresh owner isolated\n`)
  } finally {
    host.rmSync(cwd, { force: true, recursive: true })
  }
}

const phase = process.argv[2]
if (phase === 'reopen') {
  const version = process.argv[3]
  assert.ok(version)
  await reopen(version)
} else if (phase) await cut(phase)
else for (const checkpoint of ['before', 'after']) run(checkpoint)
