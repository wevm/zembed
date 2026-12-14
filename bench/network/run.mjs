/** @module Compare curl, direct Node HTTPS and Node HTTPS with the Zig request planner. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as https from 'node:https'
import * as os from 'node:os'
import * as util from 'node:util'
import * as zlib from 'node:zlib'

const rounds = Number(process.argv[2] ?? 30)
assert.ok(Number.isSafeInteger(rounds) && rounds >= 2 && rounds <= 1000 && rounds % 2 === 0)
const file = 'zig-out/bin/zembed-net.wasm'
const wasm = fs.readFileSync(file)
const meter = 'zig-out/bin/net-measure'
child.execFileSync(process.env.ZIG ?? 'zig', [
  'build-exe', 'bench/network/measure.zig', '-O', 'ReleaseSafe', `-femit-bin=${meter}`,
])
const curl = fs.realpathSync(child.execFileSync('which', ['curl'], { encoding: 'utf8' }).trim())
const hash = bytes => crypto.createHash('sha256').update(bytes).digest('hex')
const metadata = {
  rounds, cpu: os.cpus()[0].model, cores: os.availableParallelism(), arch: os.arch(),
  os: `${os.type()} ${os.release()}`, node: process.version, openssl: process.versions.openssl,
  curl: child.execFileSync(curl, ['-q', '--version'], { encoding: 'utf8' }).split('\n')[0],
  curlBytes: fs.statSync(curl).size, nodeBytes: fs.statSync(process.execPath).size,
  wasmBytes: wasm.length, wasmGzipBytes: zlib.gzipSync(wasm, { level: 9 }).length,
  wasmSha256: hash(wasm),
}

// OpenSSL emits both PEM blocks on stdout. Only the public certificate leaves the server.
const pem = child.execFileSync('openssl', [
  'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
  '-days', '1', '-subj', '/CN=local.test', '-addext', 'subjectAltName=DNS:local.test',
  '-keyout', '-', '-out', '-',
], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'] })
const cert = new crypto.X509Certificate(pem.slice(pem.indexOf('-----BEGIN CERTIFICATE')))
const certPath = `bench/network/${crypto.randomUUID()}.pem`
const payload = Buffer.alloc(1024, 97)
let requests = 0
let connections = 0
const server = https.createServer({ key: pem, cert: cert.toString() }, (req, res) => {
  assert.equal(req.headers.host, 'local.test')
  assert.equal(req.httpVersion, '1.1')
  assert.equal(req.socket.servername, 'local.test')
  assert.equal(req.url, '/')
  assert.equal(req.method, 'GET')
  requests++
  res.end(payload)
})
server.on('secureConnection', () => connections++)

const events = ['cycles', 'instructions', 'branches', 'branch-misses', 'cache-misses']
const perf = ['stat', '-x', ';', '-e', events.join(','), '--']
const probe = child.spawnSync('perf', [...perf, 'true'], { encoding: 'utf8' })
const unavailable = probe.error?.code ?? (probe.status === 0 ? null : probe.stderr.trim())
const samples = []
const exec = util.promisify(child.execFile)

function client(options) {
  const { variant, phase, count } = options
  const port = `${server.address().port}`
  if (variant === 'curl') {
    return [curl, '-q', '--silent', '--show-error', '--fail', '--http1.1', '--max-time', '5',
      '--cacert', certPath, '--connect-to', `local.test:443:127.0.0.1:${port}`,
      '-H', 'User-Agent:', '-H', 'Accept:', '-H', 'Connection: keep-alive',
      ...Array(count).fill('https://local.test/')]
  }
  return [process.execPath, 'bench/network/client.mjs', variant, phase, String(count), port, certPath]
}

async function measure(options) {
  const { phase, count } = options
  const prefix = { cold: [meter], warm: [], perf: ['perf', ...perf] }
  const command = [...prefix[phase], ...client(options)]
  requests = connections = 0
  const { stdout, stderr } = await exec(command[0], command.slice(1), {
    timeout: 30000, env: { PATH: process.env.PATH, LC_ALL: 'C' },
  })
  assert.equal(requests, count + (phase === 'warm' ? 10 : 0))
  assert.equal(connections, 1)
  if (phase === 'warm') {
    assert.equal(stderr, '')
    return JSON.parse(stdout)
  }
  assert.ok(stdout === 'a'.repeat(1024 * count))
  if (phase === 'cold') return JSON.parse(stderr)

  const values = {}
  for (const line of stderr.split('\n')) {
    const [value, , event] = line.split(';')
    if (events.includes(event) && /^\d+$/.test(value)) values[event] = Number(value)
  }
  return { ...values, raw: stderr }
}

function summarize() {
  const rows = []
  for (const key of new Set(samples.map(s => `${s.phase}/${s.count}/${s.variant}`))) {
    const group = samples.filter(s => `${s.phase}/${s.count}/${s.variant}` === key)
    const row = { key, errors: group.filter(s => s.error).length }
    for (const field of ['wallMs', 'cpuMs', 'rssKiB', 'tscTicks', ...events]) {
      const values = group.map(s => s[field]).filter(Number.isFinite).sort((a, b) => a - b)
      if (values.length !== rounds - row.errors || !values.length) continue
      for (const p of [50, 95]) {
        row[`${field}${p}`] = Number(values[Math.ceil(values.length * p / 100) - 1].toFixed(3))
      }
    }
    rows.push(row)
  }
  return rows
}

function metrics(summary) {
  const lines = [`net-wasm ${metadata.wasmBytes}B`, `net-gzip ${metadata.wasmGzipBytes}B`]
  for (const row of summary) {
    const [phase, count, variant] = row.key.split('/')
    if (phase === 'perf') continue
    const name = `${variant}-${phase}-${count}`
    lines.push(`net-errors ${name} ${row.errors}`)
    for (const p of [50, 95]) {
      lines.push(`net-wall ${name}-p${p} ${row[`wallMs${p}`]}ms`)
      lines.push(`net-cpu ${name}-p${p} ${row[`cpuMs${p}`]}ms`)
      lines.push(`net-rss ${name}-p${p} ${row[`rssKiB${p}`] * 1024}B`)
    }
  }
  return lines.join('\n') + '\n'
}

async function run(phase) {
  const orders = phase === 'warm' ? [['direct', 'zig'], ['zig', 'direct']] : [
    ['direct', 'zig', 'curl'], ['curl', 'zig', 'direct'],
    ['zig', 'curl', 'direct'], ['direct', 'curl', 'zig'],
    ['curl', 'direct', 'zig'], ['zig', 'direct', 'curl'],
  ]
  for (const count of [1, 10, 50]) {
    for (let round = 0; round < rounds; round++) {
      for (const variant of orders[round % orders.length]) {
        const sample = { phase, count, round, variant }
        try {
          samples.push({ ...sample, ...await measure(sample) })
        } catch (error) {
          samples.push({ ...sample, error: error.message })
          console.error(error.message)
          process.exitCode = 1
        }
      }
    }
  }
}

await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))
fs.writeFileSync(certPath, cert.toString(), { flag: 'wx' })
try {
  await run('cold')
  await run('warm')
  if (unavailable === null) await run('perf')
  assert.equal(hash(fs.readFileSync(file)), metadata.wasmSha256)
  const summary = summarize()
  console.error(metadata, { perfUnavailable: unavailable })
  console.error(util.inspect(summary, { compact: true, breakLength: 180 }))
  console.log(JSON.stringify({ metadata, perfUnavailable: unavailable }))
  for (const row of summary) console.log(JSON.stringify(row))
  for (const sample of samples) console.log(JSON.stringify(sample))
  if (!process.exitCode && process.env.UPHILL_METRICS) {
    fs.appendFileSync(process.env.UPHILL_METRICS, metrics(summary))
  }
} finally {
  server.close()
  fs.unlinkSync(certPath)
}
