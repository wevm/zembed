/**
 * Cut a SQLite publisher at each boundary and reopen its file and job receipt together.
 * The replacement spans 64 full blocks and a three-byte tail, all nonzero.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'

const cuts = ['partial', 'staged', 'root', 'receipt', 'committed'] as const
const blockSize = 4096
const bytes = Buffer.from(Array.from({ length: 262_147 }, (_, i) => 1 + (i % 251)))

function publish(file: string, cut: string) {
  const db = new DatabaseSync(file)
  db.exec(`PRAGMA journal_mode=WAL;
           PRAGMA synchronous=FULL;
           CREATE TABLE block(root INTEGER, pos INTEGER, data BLOB, PRIMARY KEY(root, pos));
           CREATE TABLE head(token INTEGER, root INTEGER, size INTEGER);
           CREATE TABLE receipt(job TEXT PRIMARY KEY, root INTEGER, code INTEGER);
           INSERT INTO block VALUES (1, 0, CAST('old' AS BLOB));
           INSERT INTO head VALUES (7, 1, 3);`)

  db.exec('BEGIN IMMEDIATE')
  const write = db.prepare('INSERT INTO block VALUES (2, ?, ?)')
  for (let pos = 0; pos < bytes.length; pos += blockSize) {
    write.run(pos, bytes.subarray(pos, pos + blockSize))
    if (pos === blockSize && cut === 'partial') process.kill(process.pid, 'SIGKILL')
  }
  db.exec('COMMIT')
  if (cut === 'staged') process.kill(process.pid, 'SIGKILL')

  db.exec('BEGIN IMMEDIATE')
  const swap = db.prepare('UPDATE head SET token=8, root=2, size=? WHERE token=7')
  assert.equal(swap.run(bytes.length).changes, 1)
  if (cut === 'root') process.kill(process.pid, 'SIGKILL')
  db.exec("INSERT INTO receipt VALUES ('job', 2, 7)")
  if (cut === 'receipt') process.kill(process.pid, 'SIGKILL')
  db.exec('COMMIT')
  if (cut === 'committed') process.kill(process.pid, 'SIGKILL')
  assert.fail(`Unknown cut: ${cut}`)
}

function check(cut: string) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zembed-head-'))
  const file = path.join(dir, 'head.db')
  try {
    const run = child.spawnSync(process.execPath, [import.meta.filename, cut, file], {
      encoding: 'utf8', timeout: 10_000,
    })
    assert.ifError(run.error)
    assert.equal(run.signal, 'SIGKILL', run.stderr)
    const db = new DatabaseSync(file)
    try {
      // Only the final cut follows COMMIT. A valid database alone cannot establish the pair.
      const committed = cut === 'committed'
      const expected = committed ? bytes : Buffer.from('old')
      const row = db.prepare(`SELECT token, head.root, size, receipt.root AS result, code
                              FROM head LEFT JOIN receipt ON job='job'`).get()
      assert.ok(row)
      assert.deepEqual([row.token, row.root, row.size, row.result, row.code],
        committed ? [8, 2, 262_147, 2, 7] : [7, 1, 3, null, null], cut)

      const blocks = db.prepare('SELECT pos, data FROM block JOIN head USING(root) ORDER BY pos')
      let pos = 0
      for (const block of blocks.iterate()) {
        assert.equal(block.pos, pos)
        assert.ok(block.data instanceof Uint8Array)
        assert.deepEqual(Buffer.from(block.data), expected.subarray(pos, pos + blockSize))
        pos += block.data.length
      }
      assert.equal(pos, expected.length)
    } finally {
      db.close()
    }
  } finally {
    fs.rmSync(dir, { force: true, recursive: true })
  }
}

const [, , cut, file] = process.argv
if (cut && file) publish(file, cut)
else if (cut) check(cut)
else {
  for (const point of cuts) check(point)
  process.stdout.write(`Handoff: ${cuts.length} publication cuts kept the file and receipt paired.\n`)
}
