/** Kill the Wasm owner inside SQLite and recover through Zig, Rust and Wasm. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Os } from '../../bindings/ts/dist/index.js'
import { sqlite } from '../../bindings/ts/dist/stores/index.js'

const request = { sequence: 1, stream: 'review' }

async function writer(file: string, cut: string) {
  using db = new DatabaseSync(file)
  const store = sqlite(db, { key: fs.readFileSync(0) })
  const patch = process.argv[4] === 'patch'
  const files = patch ? { '/work/log': 'A\n', '/work/second': 'D\n' } : { '/work/log': 'A' }
  await using owner = await Os.create({ files, store })
  const first = await owner.fs.readText({ path: 'log' })
  fs.writeFileSync(file + '.ref', JSON.stringify(first.file), { flush: true })
  const die = () => process.kill(process.pid, 'SIGKILL')
  db.function('die', die)
  if (cut !== 'reply') db.exec(`CREATE TEMP TRIGGER cut ${cut} BEGIN SELECT die(); END`)
  else {
    const install = store.compareExchangeHead
    store.compareExchangeHead = async (proposal) => {
      const result = await install(proposal)
      die()
      return result
    }
  }
  if (patch) {
    await owner.fs.applyPatch({
      path: '/work', ifVersion: first.file.version,
      patch: '--- a/log\n+++ b/log\n@@ -1,1 +1,1 @@\n-A\n+B\n' +
        '--- a/second\n+++ b/second\n@@ -1,1 +1,1 @@\n-D\n+X\n',
    })
  } else if (process.argv[4] === 'apply') {
    await using branch = await owner.fork()
    await branch.fs.writeFile({ path: 'log', data: 'B', mode: 'replace' })
    await branch.fs.writeText({ path: 'second', text: 'X' })
    const changes = await branch.diff()
    await branch.fs.writeFile({ path: 'second', data: 'Y', mode: 'replace' })
    await owner.apply({ changes, request })
  } else await owner.fs.edit({ file: first.file, newText: 'B', oldText: 'A', request })
  assert.fail('Owner survived the cut')
}

async function recover(cut: string, mode: string) {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-store-'))
  const file = path.join(dir.path, 'machine.db')
  const input = crypto.getRandomValues(new Uint8Array(32))
  const options = { input, timeout: 20_000 }
  const run = child.spawnSync(process.execPath, [import.meta.filename, file, cut, mode], options)
  assert.equal(run.signal, 'SIGKILL', run.stderr.toString())
  const original = JSON.parse(fs.readFileSync(file + '.ref', 'utf8'))
  child.execFileSync('zig-out/bin/sdk-store', [file, cut === 'reply' ? 'B' : 'A', mode], options)
  child.execFileSync('target/debug/examples/store_parity', [file, mode], options)
  using db = new DatabaseSync(file)
  const store = sqlite(db, { key: input })
  await using next = await Os.restore({ store })
  const before = await store.load('default')
  if (mode === 'patch') {
    assert.equal((await next.fs.readText({ path: 'second' })).text, 'X\n')
    assert.equal((await next.fs.readText({ path: 'log' })).text, 'B\nC')
    return
  }
  if (mode === 'apply') {
    assert.equal((await next.fs.readText({ path: 'second' })).text, 'X')
    assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
    await assert.rejects(next.fs.edit({ file: original, newText: 'B', oldText: 'A', request }), /mismatch/i)
    assert.deepEqual(await store.load('default'), before)
    return
  }
  const retry = await next.fs.edit({ file: original, newText: 'B', oldText: 'A', request })
  assert.deepEqual(retry, { paths: ['/work/log'], status: 'committed', version: original.version.slice(0, -1) + '3' })
  assert.deepEqual(await store.load('default'), before)
  assert.equal((await next.fs.readText({ path: 'log' })).text, 'BC')
}

if (process.argv[2]) await writer(process.argv[2], process.argv[3]!)
else for (const cut of ['BEFORE INSERT ON zembed_blocks', 'AFTER INSERT ON zembed_blocks',
  'BEFORE UPDATE ON zembed_heads', 'AFTER UPDATE ON zembed_heads', 'reply']) {
  await recover(cut, 'edit')
  await recover(cut, 'apply')
  await recover(cut, 'patch')
}
