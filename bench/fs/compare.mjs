/**
 * @module Compare in-memory file systems for JavaScript hosts on the same path calls.
 *
 * node --experimental-vfs compare.mjs [TRIALS] > bench/fs.csv
 * node --experimental-vfs compare.mjs BACKEND   (one trial, one JSON line)
 *
 * The driver runs TRIALS fresh processes per backend on Node, rotating the first backend each
 * trial, and prints one CSV row per operation and trial. Each child seeds 1,457 files, then
 * times each operation in batches: one warm-up batch whose every result it checks against the
 * source bytes, then the median of seven batch means. It ends with its CPU time and peak RSS.
 * Every call awaits a promise and returns an owned result.
 */
import * as childProcess from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as path from 'node:path'
import * as url from 'node:url'

const backends = ['zembed', 'node-vfs', 'memfs', 'just-bash', 'tmpfs']
const samples = 7
const here = path.dirname(url.fileURLToPath(import.meta.url))

/** 384 TypeScript files of 2 KiB in 24 modules, a 64 KiB file and an 8 MiB file. */
function fixture() {
  const files = []
  for (let m = 0; m < 24; m++)
    for (let f = 0; f < 16; f++) {
      const head = `export const m${m}f${f} = ${m * 16 + f}\n`
      files.push([`/work/src/m${m}/f${f}.ts`, Buffer.from(head.padEnd(2048, '/'))])
    }
  for (let n = 0; n < 1071; n++) files.push([`/work/docs/d${n}.md`, Buffer.from(`# ${n}\n`)])
  files.push([`/work/small`, lines(64 << 10)], [`/work/log`, lines(8 << 20)])
  return files
}

/** Distinct 64-byte ASCII lines filling `size` bytes. */
function lines(size) {
  const bytes = Buffer.alloc(size)
  for (let i = 0; i < size / 64; i++)
    bytes.write(`A${i.toString(16).padStart(8, '0')}${'x'.repeat(54)}\n`, i * 64)
  return bytes
}

/** One backend's path calls: readFile, writeFile, appendFile, stat and readdir. */
async function open(name, files) {
  if (name === 'zembed') {
    // The SDK compiled to JavaScript, as the package ships, with the shell bench's layout.
    const root = process.env.ZEMBED_BENCH_TS
    if (!root) throw new Error('ZEMBED_BENCH_TS names the compiled TypeScript SDK')
    const { Runtime } = await import(path.join(root, 'src/index.js'))
    const { fs: tool } = await import(path.join(root, 'src/tools/index.js'))
    const runtime = await Runtime.create({ files: Object.fromEntries(files), tools: [tool()] })
    return runtime.fs
  }
  if (name === 'node-vfs') {
    const vfs = (await import('node:vfs')).create()
    await seed(vfs.promises, files)
    return vfs.promises
  }
  if (name === 'memfs') {
    const { Volume } = await import('memfs')
    const volume = new Volume()
    await seed(volume.promises, files)
    return volume.promises
  }
  if (name === 'just-bash') {
    const { InMemoryFs } = await import('just-bash')
    const memory = new InMemoryFs(Object.fromEntries(files))
    return {
      appendFile: (p, d) => memory.appendFile(p, d),
      readFile: (p) => memory.readFileBuffer(p),
      readdir: (p) => memory.readdir(p),
      stat: (p) => memory.stat(p),
      writeFile: (p, d) => memory.writeFile(p, d),
    }
  }
  if (name === 'tmpfs') {
    // The kernel's own memory file system, outside any runtime, through node:fs.
    const root = fs.mkdtempSync('/dev/shm/zembed-fs-')
    process.on('exit', () => fs.rmSync(root, { force: true, recursive: true }))
    const real = fs.promises
    const at = (p) => path.join(root, p)
    const host = {
      mkdir: (p, o) => real.mkdir(at(p), o),
      writeFile: (p, d) => real.writeFile(at(p), d),
    }
    await seed(host, files)
    return {
      appendFile: (p, d) => real.appendFile(at(p), d),
      readFile: (p) => real.readFile(at(p)),
      readdir: (p) => real.readdir(at(p)),
      stat: (p) => real.stat(at(p)),
      writeFile: (p, d) => real.writeFile(at(p), d),
    }
  }
  throw new Error(`unknown backend ${name}`)
}

/** Creates each parent directory, then writes each file. */
async function seed(api, files) {
  for (const dir of new Set(files.map(([p]) => path.dirname(p))))
    await api.mkdir(dir, { recursive: true })
  for (const [p, data] of files) await api.writeFile(p, data)
}

function digest(bytes) {
  return crypto.createHash('sha256').update(bytes).digest('hex')
}

/** The median of seven batch means in nanoseconds per call, after one checked warm-up. */
async function time(rounds, call, check) {
  const means = []
  for (let batch = 0; batch <= samples; batch++) {
    const start = performance.now()
    for (let n = 0; n < rounds; n++) {
      const result = await call(n)
      if (batch === 0) check(result, n)
    }
    if (batch > 0) means.push(((performance.now() - start) * 1e6) / rounds)
  }
  return means.sort((a, b) => a - b)[samples >> 1]
}

async function child(name) {
  const files = fixture()
  const small = files.at(-2)[1]
  const log = files.at(-1)[1]
  const start = performance.now()
  const api = await open(name, files)
  const seeded = performance.now() - start
  const equal = (want) => (got) => {
    if (digest(got) !== digest(want)) throw new Error(`${name} returned other bytes`)
  }
  const flipped = Buffer.from(small).reverse()
  const bigFlip = Buffer.from(log).reverse()
  const line = Buffer.from(`${'z'.repeat(63)}\n`)
  const ops = {
    'read-64k': await time(4096, () => api.readFile('/work/small'), equal(small)),
    'read-8m': await time(16, () => api.readFile('/work/log'), equal(log)),
    'write-64k': await time(
      1024,
      (n) => api.writeFile('/work/small', n % 2 ? small : flipped),
      () => {},
    ),
    'write-8m': await time(16, (n) => api.writeFile('/work/log', n % 2 ? log : bigFlip), () => {}),
    'append-64': await time(4096, () => api.appendFile('/work/append', line), () => {}),
    stat: await time(
      4096,
      (n) => api.stat(`/work/src/m${n % 24}/f${n % 16}.ts`),
      (s) => {
        if (Number(s.size) !== 2048) throw new Error(`${name} stat size ${s.size}`)
      },
    ),
    readdir: await time(
      1024,
      (n) => api.readdir(`/work/src/m${n % 24}`),
      (list) => {
        if (list.length !== 16) throw new Error(`${name} listed ${list.length}`)
      },
    ),
  }
  // Both writes ran an even count, so each file holds its original bytes again.
  equal(small)(await api.readFile('/work/small'))
  equal(log)(await api.readFile('/work/log'))
  const appended = await api.readFile('/work/append')
  if (appended.length !== 4096 * (samples + 1) * 64) throw new Error(`${name} lost appends`)
  const cpu = process.cpuUsage()
  const usage = process.resourceUsage()
  const report = { cpu_ms: (cpu.user + cpu.system) / 1e3, rss_kib: usage.maxRSS, seed_ms: seeded }
  process.stdout.write(`${JSON.stringify({ ...ops, ...report })}\n`)
  process.exit(0)
}

function driver(trials) {
  process.stdout.write('backend,trial,metric,value\n')
  for (let trial = 0; trial < trials; trial++) {
    const order = backends.map((_, i) => backends[(i + trial) % backends.length])
    for (const name of order) {
      const out = childProcess.execFileSync(
        process.execPath,
        ['--experimental-vfs', '--no-warnings', path.join(here, 'compare.mjs'), name],
        { encoding: 'utf8', maxBuffer: 1 << 20 },
      )
      for (const [metric, value] of Object.entries(JSON.parse(out)))
        process.stdout.write(`${name},${trial},${metric},${value.toFixed(3)}\n`)
    }
  }
}

const arg = process.argv[2] ?? '7'
if (backends.includes(arg)) await child(arg)
else driver(Number(arg))
