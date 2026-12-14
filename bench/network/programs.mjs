/** @module Compare fresh SDK command jobs and native clients on one loopback listener. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as sql from 'node:sqlite'
import * as util from 'node:util'
import { fixture } from './fixture.mjs'

const cache = '.zig-cache/network'
const bundle = 'zig-out/bin/program.mjs'
const image = 'zig-out/bin/zembed-net.wasm'
const meter = `${cache}/meter`
const exec = util.promisify(child.execFile)
const run = (cmd, ...args) => child.execFileSync(cmd, args, { encoding: 'utf8' }).trim()
const sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex')
const env = { LC_ALL: 'C', GIT_CONFIG_NOSYSTEM: '1', GIT_CONFIG_GLOBAL: '/dev/null' }
const cases = {
  get: ['sdk-curl', 'curl', 'sdk-wget', 'wget'],
  post: ['sdk-curl', 'curl'],
  raw: ['sdk-git', 'curl', 'wget'],
  git: ['sdk-git', 'git'],
}

function metadata(rounds) {
  const status = fs.readFileSync('/proc/self/status', 'utf8')
  const affinity = status.match(/^Cpus_allowed_list:\s*(.+)$/m)
  assert.match(affinity[1], /^\d+$/, 'Pin the fixture with taskset')
  const files = { meter }
  const versions = { node: process.version, zig: run('zig', 'version') }
  if (process.argv[4] === '--native') {
    files.native = 'zig-out/bin/network-sdk'
    versions.sqlite = run('pkg-config', '--modversion', 'sqlite3')
  } else {
    assert.equal(process.argv[4], undefined)
    const jobs = 'zig-out/bin/zembed-jobs.wasm'
    Object.assign(files, { node: process.execPath, bundle, image, jobs })
    versions.bun = run('bun', '-v')
    versions.binaryen = run('wasm-opt', '--version')
  }
  for (const tool of ['curl', 'wget', 'git']) {
    files[tool] = run('which', tool)
    versions[tool] = run(tool, '--version').split('\n')[0]
  }
  files.helper = `${run('git', '--exec-path')}/git-remote-http`
  const binaries = {}
  for (const [key, path] of Object.entries(files)) {
    binaries[key] = { path, bytes: fs.statSync(path).size, sha256: sha(fs.readFileSync(path)) }
  }
  const clientCpu = Number(process.argv[3] ?? 2)
  assert.ok(Number.isInteger(clientCpu) && clientCpu >= 0 && clientCpu !== Number(affinity[1]))
  return { rounds, revision: run('git', 'rev-parse', 'HEAD'), versions, binaries,
    clientCpu, fixtureCpu: Number(affinity[1]), cpu: os.cpus()[0].model, kernel: os.release() }
}

function commands(port, options) {
  const { binaries, dir } = options
  const base = `http://127.0.0.1:${port}`
  const host = 'Host: local.test'
  const refs = `${base}/repo.git/info/refs?service=git-upload-pack`
  const curl = [binaries.curl.path, '-q', '-fsS', '-H', host]
  const wget = [binaries.wget.path, '--no-config', '-q', '-O', '-', '--header', host]
  return {
    get: { curl: [...curl, `${base}/data`], wget: [...wget, `${base}/data`] },
    post: { curl: [...curl, '--data-binary', `@${dir}/data`, `${base}/echo`] },
    raw: { curl: [...curl, refs], wget: [...wget, refs] },
    git: { git: [binaries.git.path, '-c', 'protocol.version=0', '-c', `http.extraHeader=${host}`,
      'ls-remote', '--heads', `${base}/repo.git`] },
  }
}

function journal(path, body) {
  using db = new sql.DatabaseSync(path, { readOnly: true })
  assert.equal(db.prepare('SELECT used FROM zembed_net_owners').get().used, 1)
  const rows = db.prepare('SELECT hop, CAST(outcome AS TEXT) AS saved FROM zembed_net_hops').all()
  assert.equal(rows.length, 1)
  assert.equal(rows[0].hop, 0)
  const { response } = JSON.parse(rows[0].saved)
  assert.equal(response.status, 200)
  assert.equal(response.body, body.toString('hex'))
}

function* schedule(rounds) {
  for (let round = 0; round < rounds; round++) {
    for (const [name, clients] of Object.entries(cases)) {
      const start = round % clients.length
      const order = [...clients.slice(start), ...clients.slice(0, start)]
      if (Math.floor(round / clients.length) % 2) order.reverse()
      for (const client of order) yield { round, name, client }
    }
  }
}

async function collect(meta) {
  using temp = fs.mkdtempDisposableSync(`${cache}/jobs-`)
  const dir = temp.path
  fs.writeFileSync(`${dir}/data`, Buffer.from(Array.from({ length: 32768 }, (_, i) => i & 255)))
  const server = await fixture(dir)
  const rows = []
  try {
    const cli = commands(server.port, { dir, binaries: meta.binaries })
    for (const key of schedule(meta.rounds)) {
      const { client, name } = key
      const path = `${dir}/${rows.length}.db`
      const sdk = client.startsWith('sdk-')
      const args = (() => {
        if (!sdk) return cli[name][client]
        const input = `${dir}/data`
        const port = String(server.port)
        const native = meta.binaries.native
        if (native) return [native.path, port, path, name, client.slice(4), input]
        return [process.execPath, bundle, port, name, '1', path, image, client.slice(4), input]
      })()
      const pinned = ['-c', String(meta.clientCpu), meter, ...args]
      const { stdout, stderr } = await exec('taskset', pinned, {
        encoding: 'buffer', timeout: 15000, env: { ...env, PATH: process.env.PATH },
      })
      const body = server.check(name, 1, stdout)
      if (sdk) journal(path, body)
      rows.push({ ...key, nativeSha256: meta.binaries.native?.sha256,
        ...JSON.parse(stderr.toString()), bytes: stdout.length,
        sha256: sha(stdout), journalBytes: sdk ? fs.statSync(path).size : 0 })
    }
  } finally {
    await server.close()
  }
  return rows
}

function validate(meta, rows) {
  checkRounds(meta.rounds)
  const keys = [...schedule(meta.rounds)]
  assert.equal(rows.length, keys.length)
  const outputs = new Map()
  for (const [i, row] of rows.entries()) {
    const { round, name, client, bytes, sha256 } = row
    assert.equal(row.nativeSha256, meta.binaries.native?.sha256)
    assert.deepEqual({ round, name, client }, keys[i])
    for (const n of [bytes, row.cpuMs, row.wallMs, row.rssKiB]) {
      assert.ok(Number.isFinite(n) && n > 0)
    }
    assert.match(sha256, /^[a-f0-9]{64}$/)
    if (!outputs.has(name)) outputs.set(name, { bytes, sha256 })
    assert.deepEqual({ bytes, sha256 }, outputs.get(name))
  }
}

function checkRounds(n) {
  assert.ok(Number.isInteger(n) && n > 0 && n <= 120 && n % 12 === 0)
}

function report(meta, rows) {
  const { rounds, revision, cpu, clientCpu, fixtureCpu, kernel, versions, binaries } = meta
  const print = line => process.stdout.write(`${line}\n`)
  const native = binaries.native
  print(native ? '# Native Zig network programs on loopback\n' : '# Network programs on loopback\n')
  print(`The [runner](programs.mjs) checked ${rows.length} fresh processes at \`${revision}\`.`)
  print(`Each row covers ${rounds} rotated rounds on ${cpu}, Linux ${kernel}.`)
  print(`Clients ran on CPU ${clientCpu} and the fixture on CPU ${fixtureCpu}.\n`)
  if (native) {
    print('SDK rows include Zig HTTP and a fresh SQLite journal. CLI rows skip the journal.')
    print('All clients use plain HTTP. This run ranks only the clients below.\n')
    print('[Method and commands](README.md#native-zig-sdk) · [Raw samples](native.jsonl)\n')
  } else {
    print('[Method and commands](README.md#network-programs) · [Raw samples](programs.jsonl)\n')
  }
  print('Lower medians win (bold). Wall also shows p95. Both use nearest ranks.\n')
  const labels = { get: 'GET', post: 'POST', raw: 'Git packets', git: 'Git heads' }
  const fields = ['wallMs', 'cpuMs', 'rssKiB']
  print('| Case | Client | Output B | Wall ms | p95 ms | CPU ms | Peak KiB |')
  print('| --- | --- | ---: | ---: | ---: | ---: | ---: |')
  const comparisons = []
  for (const [name, clients] of Object.entries(cases)) {
    const results = clients.map(client => {
      const group = rows.filter(row => row.name === name && row.client === client)
      const rank = (field, p) => group.map(row => row[field]).sort((a, b) => a - b)[
        Math.ceil(rounds * p) - 1]
      return { client, bytes: group[0].bytes, p95: rank('wallMs', 0.95),
        values: fields.map(field => rank(field, 0.5)) }
    }).sort((a, b) => a.values[0] - b.values[0])
    const best = fields.map((_, i) => Math.min(...results.map(row => row.values[i])))
    for (const { client, bytes, p95, values } of results) {
      const cells = values.map((value, i) => {
        const text = i === 2 ? String(value) : value.toFixed(3)
        return value === best[i] ? `**${text}**` : text
      })
      cells.splice(1, 0, p95.toFixed(3))
      print(`| ${labels[name]} | ${client} | ${bytes} | ${cells.join(' | ')} |`)
      if (!client.startsWith('sdk-')) continue
      const rival = results.find(row => !row.client.startsWith('sdk-'))
      const ratio = values[0] / rival.values[0]
      const verdict = ['win', 'tie', 'loss'][1 + Math.sign(ratio - 1)]
      const pair = `| ${labels[name]} | ${client} | ${rival.client} |`
      comparisons.push(`${pair} ${ratio.toFixed(2)}× | ${verdict} |`)
    }
  }
  print('\n## SDK wall time against the fastest external client\n')
  print('| Case | SDK | CLI | SDK / CLI | SDK result |\n| --- | --- | --- | ---: | --- |')
  for (const line of comparisons) print(line)
  print('\n## File sizes exclude shared libraries\n')
  if (native) {
    print(`Zig ${versions.zig} ReleaseSafe, SQLite ${versions.sqlite}.`)
  } else {
    print(`Node ${versions.node}, Bun ${versions.bun}, Zig ${versions.zig}, ${versions.binaryen}.`)
  }
  print(`${versions.curl.split(' (')[0]}, ${versions.wget.split(' built')[0]}, ${versions.git}.\n`)
  print('| File | Bytes |\n| --- | ---: |')
  for (const [key, file] of Object.entries(binaries)) {
    if (key !== 'meter') print(`| \`${file.path}\` | ${file.bytes} |`)
  }
}

if (process.argv[2] === '--report') {
  const lines = fs.readFileSync(0, 'utf8').trim().split('\n')
  const [meta, ...rows] = lines.map(line => JSON.parse(line))
  validate(meta, rows)
  report(meta, rows)
} else {
  const rounds = Number(process.argv[2] ?? 24)
  checkRounds(rounds)
  const meta = metadata(rounds)
  const rows = await collect(meta)
  validate(meta, rows)
  for (const row of [meta, ...rows]) process.stdout.write(`${JSON.stringify(row)}\n`)
}
