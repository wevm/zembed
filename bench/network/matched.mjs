/** @module Check traffic, outputs and durable outcomes before accepting each timing. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as sql from 'node:sqlite'
import * as util from 'node:util'
import { fixture } from './fixture.mjs'

const rounds = Number(process.argv[2] ?? 12)
assert.ok(Number.isInteger(rounds) && rounds > 0 && rounds <= 100)
const cache = '.zig-cache/network'
const reference = `${cache}/release/reference`
const images = { sdk: 'zig-out/bin/zembed-net.wasm' }
if (process.argv[3]) images.base = process.argv[3]
const variants = ['nano', ...Object.keys(images)]
const exec = util.promisify(child.execFile)
const report = row => process.stdout.write(`${JSON.stringify(row)}\n`)
const bundle = `${cache}/sdk.mjs`
child.execFileSync('bun', [
  'build', 'bench/network/sdk.mjs', '--target=node', `--outfile=${bundle}`,
])
const binaries = { nano: reference, node: process.execPath, bundle, ...images }
const sizes = Object.entries(binaries).map(([key, file]) => [key, {
  bytes: fs.statSync(file).size,
  sha256: crypto.createHash('sha256').update(fs.readFileSync(file)).digest('hex'),
}])
report({
  rounds, node: process.version, cpu: os.cpus()[0].model, binaries: Object.fromEntries(sizes),
})

function verify(path, expected) {
  const db = new sql.DatabaseSync(path, { readOnly: true })
  try {
    assert.equal(db.prepare('SELECT used FROM zembed_net_owners').get().used, expected.count)
    const rows = db.prepare('SELECT hop, CAST(outcome AS TEXT) AS saved FROM zembed_net_hops')
    const body = expected.body.toString('hex')
    let n = 0
    for (const row of rows.iterate()) {
      const { response } = JSON.parse(row.saved)
      assert.equal(row.hop, 0)
      assert.equal(response.status, 200)
      assert.equal(response.body, body)
      n++
    }
    assert.equal(n, expected.count)
  } finally {
    db.close()
  }
}

async function batch(server, options) {
  const { variant, name, count, path } = options
  const args = [String(server.port), name, String(count)]
  const client = variant === 'nano' ? [reference, ...args] : [
    process.execPath, bundle, ...args, path, images[variant],
  ]
  const { stdout, stderr } = await exec(`${cache}/meter`, client, {
    encoding: 'buffer', maxBuffer: 4 << 20, timeout: 30000, env: { LC_ALL: 'C' },
  })
  const body = server.check(name, count, stdout)
  if (variant !== 'nano') verify(path, { body, count })
  const lines = stderr.toString().trim().split('\n')
  assert.equal(lines.length, 2)
  const [first, total] = JSON.parse(lines[0])
  assert.ok(first > 0 && first <= total)
  const warmMs = count > 1 ? (total - first) / (count - 1) / 1e6 : null
  const journalBytes = variant === 'nano' ? null : fs.statSync(path).size
  return { loopMs: total / 1e6, warmMs, journalBytes, ...JSON.parse(lines[1]) }
}

const dir = fs.mkdtempSync(`${cache}/run-`)
const server = await fixture(dir)
try {
  for (const name of ['post', 'git']) for (const count of [1, 10, 50]) {
    for (let round = 0; round < rounds; round++) {
      const start = round % variants.length
      const order = [...variants.slice(start), ...variants.slice(0, start)]
      if (Math.floor(round / variants.length) % 2) order.reverse()
      for (const variant of order) {
        const key = { name, count, round, variant }
        const path = `${dir}/${variant}-${round}-${name}-${count}.db`
        try {
          const metrics = await batch(server, { ...key, path })
          report({ ...key, ...metrics })
        } catch (error) {
          report({ ...key, error: error.message })
          throw error
        }
      }
    }
  }
} finally {
  await server.close()
  fs.rmSync(dir, { recursive: true })
}
