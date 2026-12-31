/** Kill the Wasm owner inside SQLite and recover through Zig, Rust and Wasm. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Runtime } from '../../bindings/ts/dist/index.js'
import { sqlite } from '../../bindings/ts/dist/stores/index.js'
import * as programs from './programs.ts'

const claimant = process.argv[2] ? '' : programs.zig('sdk-store')
const request = { sequence: 1, stream: 'review' }

async function writer(file: string, cut: string) {
  using db = new DatabaseSync(file)
  const store = sqlite(db, { key: fs.readFileSync(0) })
  await using owner = await Runtime.create({ files: { '/work/log': 'A' }, store })
  const first = await owner.fs.readText('log')
  fs.writeFileSync(file + '.ref', JSON.stringify(first.file), { flush: true })
  const die = () => process.kill(process.pid, 'SIGKILL')
  db.function('die', die)
  if (cut !== 'reply') db.exec(`CREATE TEMP TRIGGER cut ${cut} BEGIN SELECT die(); END`)
  else {
    const install = store.compareExchange
    store.compareExchange = async (proposal) => {
      const result = await install(proposal)
      die()
      return result
    }
  }
  await owner.fs.edit(first.file, { newText: 'B', oldText: 'A', request })
  assert.fail('Owner survived the cut')
}

async function recover(cut: string) {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-store-'))
  const file = path.join(dir.path, 'machine.db')
  const input = crypto.getRandomValues(new Uint8Array(32))
  const options = { input, timeout: 20_000 }
  const run = child.spawnSync(process.execPath, [import.meta.filename, file, cut], options)
  assert.equal(run.signal, 'SIGKILL', run.stderr.toString())
  const original = JSON.parse(fs.readFileSync(file + '.ref', 'utf8'))
  child.execFileSync(claimant, [file, cut === 'reply' ? 'B' : 'A'], options)
  child.execFileSync('target/debug/examples/store_parity', [file], options)
  using db = new DatabaseSync(file)
  const store = sqlite(db, { key: input })
  await using next = await Runtime.restore({ store })
  const before = await store.load('default')
  const retry = await next.fs.edit(original, { newText: 'B', oldText: 'A', request })
  assert.deepEqual(retry, { paths: ['/work/log'], status: 'committed', version: original.version.slice(0, -1) + '3' })
  assert.deepEqual(await store.load('default'), before)
  assert.equal((await next.fs.readText('log')).text, 'BC')
}

if (process.argv[2]) await writer(process.argv[2], process.argv[3]!)
else for (const cut of ['BEFORE INSERT ON zembed_blocks', 'AFTER INSERT ON zembed_blocks',
  'BEFORE UPDATE ON zembed_heads', 'AFTER UPDATE ON zembed_heads', 'reply']) await recover(cut)
