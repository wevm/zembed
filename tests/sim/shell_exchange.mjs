// A writer can lose its acknowledgment after a committed append. Only the receipt
// authorizes resumption. Neither fresh owner inherits the old arena or a file handle.
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import { mkdtempSync, readFileSync, rmSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'

const [, file, native, image] = process.argv
if (native === 'commit') {
  const db = new DatabaseSync(image)
  const row = db.prepare('SELECT head FROM state').get()
  const head = Buffer.from(row.head)
  const data = head.subarray(40 + head.readUInt32LE(32))
  db.prepare('UPDATE state SET log = log || ?, receipt = ?').run(data.toString(), head.subarray(0, 32))
  process.kill(process.pid, 'SIGKILL')
}

const module = await WebAssembly.compile(readFileSync(image))
function poll(input, odd) {
  const child = spawnSync(native, [], { input, timeout: 5000 })
  assert.equal(child.status, 0, child.stderr.toString())
  const w = new WebAssembly.Instance(module).exports
  new Uint8Array(w.memory.buffer, w.incoming(), input.length).set(input)
  const n = w.advance(input.length)
  assert.ok(n > 0)
  const bytes = Buffer.from(new Uint8Array(w.memory.buffer, w.outgoing(), n))
  assert.deepEqual(bytes, child.stdout)
  return odd ? bytes : child.stdout
}

let local = Buffer.of(0xff, 0)
for (let i = 0; i <= 8; i++) local = poll(local, i % 2)
assert.deepEqual(local, Buffer.from('hi'))

const dir = mkdtempSync(join(tmpdir(), 'shell-exchange-'))
const path = join(dir, 'store')
try {
  const db = new DatabaseSync(path)
  db.exec(`CREATE TABLE state(head BLOB, log TEXT, receipt BLOB);
           INSERT INTO state VALUES (NULL, '', NULL)`)
  let input = Buffer.alloc(0)
  let id = 0
  for (let cut = 0; cut < 128; cut++) {
    const head = poll(input, cut % 2)
    db.prepare('UPDATE state SET head = ?, receipt = NULL').run(head)
    const end = 40 + head.readUInt32LE(32)
    if (head[36] === 2) {
      assert.equal(id, 3)
      assert.equal(head.subarray(end).toString(), '1234567B')
      assert.equal(db.prepare('SELECT log FROM state').get().log, '1234567B')
      db.close()
      process.stderr.write(`shell exchange: ${cut + 1} identical heads, SIGKILL after append, 1234567B\n`)
      break
    }
    input = head.subarray(0, end)
    if (head[36] === 1) {
      assert.equal(head[38], ++id)
      assert.equal(head[39], id === 3 ? 0 : 2)
      if (id === 2) {
        const child = spawnSync(process.execPath, [file, 'commit', path], {timeout: 5000})
        assert.equal(child.signal, 'SIGKILL')
        const saved = db.prepare('SELECT * FROM state').get()
        assert.equal(saved.log, '1234567')
        input = Buffer.from(saved.head).subarray(0, end)
        input[36] = 0
        assert.deepEqual(poll(input, true), Buffer.of(4))
        assert.deepEqual(Buffer.from(saved.receipt), input.subarray(0, 32))
        input[36] = 1
        db.exec("UPDATE state SET log = log || 'B'")
      } else if (id === 3) {
        input = Buffer.concat([input, Buffer.from(db.prepare('SELECT log FROM state').get().log)])
      } else assert.equal(head.length, end)
    }
    assert.ok(cut < 127)
  }
} finally {
  rmSync(dir, { recursive: true, force: true })
}
