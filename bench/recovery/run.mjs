/** @module Rotate independent save/resume pairs across native and Wasm checkpoint engines. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as zlib from 'node:zlib'

const rounds = Number(process.argv[2] ?? 20)
assert.ok(Number.isInteger(rounds) && rounds > 0 && rounds <= 1000)
const prefix = process.argv[3] ?? 'zig-out/run'
const subjects = ['copy.so', 'zembed.so', 'copy.wasm', 'zembed.wasm']
if (process.argv[4] === '--controls') subjects.splice(1, 3, 'copy.wasm')
if (process.argv[4] === '--pipelines') {
  subjects.splice(0, 4, 'zembed.so', 'zembed.wasm', 'pipeline.mjs')
  assert.equal(os.availableParallelism(), 1)
  assert.equal(rounds % subjects.length, 0)
}
const modulePath = name => name.endsWith('.mjs') ? `./${name}` : `./zig-out/${name}`
const raw = `${prefix}.jsonl`
fs.rmSync(`${prefix}.metrics`, { force: true })
const digest = bytes => crypto.createHash('sha256').update(bytes).digest('hex')
const binaries = subjects.map(name => {
  const bytes = fs.readFileSync(modulePath(name))
  return { name, size: bytes.length, gzip: zlib.gzipSync(bytes, { level: 9 }).length,
    sha256: digest(bytes) }
})
const events = ['cycles:u', 'instructions:u', 'cache-misses:u']
const flags = ['stat', '--no-big-num', '-x', ';', '-e', events.join(','), '--']
const spawn = (exe, args) => child.spawnSync(exe, args, { encoding: 'utf8', timeout: 60000 })
const probe = spawn('perf', [...flags, 'true'])
const counters = result => Object.fromEntries(result.stderr.split('\n').flatMap(line => {
  const [value, , event] = line.split(';')
  return events.includes(event) && /^\d+$/.test(value) ? [[event, Number(value)]] : []
}))
const perf = probe.status === 0 && Object.keys(counters(probe)).length > 0
const host = {
  time: new Date(), cpu: os.cpus()[0].model, kernel: os.release(), arch: os.arch(),
  affinity: fs.readFileSync('/proc/self/status', 'utf8').match(/Cpus_allowed_list:\s*(.+)/)[1],
  eventSources: fs.readdirSync('/sys/bus/event_source/devices'),
  fs: spawn('stat', ['-f', '-c', '%T', 'zig-out']).stdout.trim(),
  node: process.version, sqlite: process.versions.sqlite,
  zig: spawn(process.env.ZIG ?? 'zig', ['version']).stdout.trim(),
  binaryen: spawn(process.env.WASM_OPT ?? 'wasm-opt', ['--version']).stdout.trim(),
  inputSha256: digest(fs.readFileSync('../../LICENSE-APACHE')),
  perf: perf ? events : probe.error?.code ?? probe.stderr.trim(), rounds, binaries,
}
fs.writeFileSync(`${prefix}.host.json`, JSON.stringify(host, null, 2) + '\n')
fs.writeFileSync(raw, '')

function sample(row, db) {
  const args = ['--no-warnings', 'worker.mjs', modulePath(row.name), db, row.phase, row.n]
  const start = process.hrtime.bigint()
  const result = perf ? spawn('perf', [...flags, process.execPath, ...args])
    : spawn(process.execPath, args)
  const processMs = Number(process.hrtime.bigint() - start) / 1e6
  if (result.status !== 0) {
    return { ...row, error: String(result.error ?? (result.stderr || result.signal)).slice(-1500) }
  }
  const stats = JSON.parse(result.stdout)
  return { ...row, ...stats, processMs, counters: perf ? counters(result) : null }
}

const rows = []
for (let round = 0; round < rounds; round++) {
  for (const n of [1, 10, 50]) {
    for (let i = 0; i < subjects.length; i++) {
      const name = subjects[(i + round) % subjects.length]
      const dir = fs.mkdtempSync('zig-out/work-')
      try {
        for (const phase of ['save', 'resume']) {
          const row = sample({ round, name, n, phase }, `${dir}/db`)
          fs.appendFileSync(raw, JSON.stringify(row) + '\n')
          rows.push(row)
          if (row.error) {
            process.exitCode = 1
            process.stderr.write(`${name} ${phase} ${row.error}\n`)
            break
          }
        }
      } finally {
        fs.rmSync(dir, { recursive: true })
      }
    }
  }
}

function percentile(values, fraction) {
  values.sort((a, b) => a - b)
  return values[Math.ceil(values.length * fraction) - 1]
}

const lines = []
const summary = []
for (const binary of binaries) {
  const subject = binary.name.replace('.so', '-native').replace('.wasm', '-wasm')
  lines.push(`${subject}: recovery-size ${binary.size}B`)
  for (const n of [1, 10, 50]) {
    for (const phase of ['save', 'resume']) {
      const group = rows.filter(r => r.name === binary.name && r.n === n && r.phase === phase)
      const good = group.filter(r => !r.error)
      const stat = { subject, n, phase, ok: good.length, errors: group.length - good.length,
        skipped: rounds - group.length }
      summary.push(stat)
      if (good.length !== rounds) continue
      for (const key of ['wallMs', 'cpuMs', 'processMs', 'peakBytes', 'writes', 'retained',
        'dbBytes', ...events]) {
        const data = good.map(r => r[key] ?? r.counters?.[key])
        if (data.every(Number.isFinite)) {
          stat[key] = [percentile(data, 0.5), percentile(data, 0.95)]
        }
      }
      if (phase !== 'resume') continue
      const tag = `${subject}: recovery-${n}`
      lines.push(`${tag}-p50 ${stat.wallMs[0]}ms`, `${tag}-p95 ${stat.wallMs[1]}ms`,
        `${tag}-cpu ${stat.cpuMs[0]}ms`, `${tag}-rss ${stat.peakBytes[0]}B`,
        `${tag}-retained ${stat.retained[0]}B`)
    }
  }
}
fs.writeFileSync(`${prefix}.summary.json`, JSON.stringify(summary, null, 2) + '\n')
if (!process.exitCode) {
  const metrics = lines.join('\n') + '\n'
  fs.writeFileSync(`${prefix}.metrics`, metrics)
  if (process.env.UPHILL_METRICS) fs.appendFileSync(process.env.UPHILL_METRICS, metrics)
  else process.stdout.write(metrics)
}
