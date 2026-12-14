/** Compare warm private workspaces, Node files and owned memory copies. @module */
import * as assert from 'node:assert/strict'
import * as buffer from 'node:buffer'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs/promises'
import * as os from 'node:os'
import * as path from 'node:path'
import type { Match } from '../bindings/ts/dist/Files.js'
import type { Os } from '../bindings/ts/dist/Os.js'

const root = '/work/src'
const source = `${root}/run.zig`
const names = [
  'cell/cell.zig',
  'cell/cellrun.zig',
  'cell/main.zig',
  'cell/prelude.js',
  'cell/wasm.zig',
  'loop.zig',
  'regexp.zig',
  'run.zig',
  'vm.zig',
]
const files: Record<string, Buffer> = Object.fromEntries(
  await Promise.all(
    names.map(async (name) => [
      `${root}/${name}`,
      await fs.readFile(new URL(`../src/${name}`, import.meta.url)),
    ]),
  ),
)
const corpus = crypto.createHash('sha256')
for (const [file, data] of Object.entries(files)) corpus.update(file).update(data)
const digest = corpus.digest('hex')
const total = Object.values(files).reduce((sum, data) => sum + data.length, 0)
const input = files[source]!
const length = 64 << 10
const needle = 'pub fn '
const expected = Object.entries(files).flatMap((entry) => {
  const [file, data] = entry
  const text = data.toString()
  return Array.from(text.matchAll(/pub fn /g), (match) => {
    const before = text.slice(0, match.index)
    const startByte = Buffer.byteLength(before)
    return {
      endByte: startByte + needle.length,
      line: before.split('\n').length,
      path: file,
      startByte,
    }
  })
})
const zig = Object.keys(files).filter((file) => file.endsWith('.zig'))
const targets = [source, `${root}/vm.zig`]
const oldLine = 'const assert = std.debug.assert;'
const newLine = 'const assert = std.debug.assert; // Checked.'
const lines = targets.map((file) => files[file]!.toString().split('\n').indexOf(oldLine) + 1)
assert.ok(lines.every((line) => line > 0))
assert.ok(input.length > length)

type Session = { dir: string; os?: Os<'fs'>; memory?: Uint8Array }
type Sample = {
  backend: string
  sessions: number
  round: number
  sha256: string
  wasm_sha256?: string
  seeded_bytes: number
}
type Row = Sample & {
  workload: string
  operations: number
  bytes: number
  wall_ns: number
  cpu_us: number
  rss_bytes: number
  peak_bytes: number
}

async function scan(session: Session, grep: boolean) {
  const sdk = session.os?.fs
  if (sdk) {
    if (!grep) return sdk.glob({ path: root, pattern: '**/*.zig' })
    return sdk.grep({ path: root, text: needle })
  }
  const entries = await fs.readdir(session.dir, { recursive: true, withFileTypes: true })
  const paths: string[] = []
  const matches: Match[] = []
  for (const entry of entries) {
    if (!entry.isFile()) continue
    const name = path.join(entry.parentPath, entry.name)
    const file = `${root}/${path.relative(session.dir, name)}`
    if (!grep) {
      if (path.matchesGlob(file.slice(root.length + 1), '**/*.zig')) paths.push(file)
      continue
    }
    const data = await fs.readFile(name)
    if (!buffer.isUtf8(data)) continue
    let line = 1
    let cursor = 0
    for (let at = data.indexOf(needle); at >= 0; at = data.indexOf(needle, cursor)) {
      for (; cursor < at; cursor++) if (data[cursor] === 10) line++
      cursor = at + needle.length
      matches.push({ endByte: cursor, line, path: file, startByte: at })
    }
  }
  return grep ? { matches, truncated: false } : { paths, truncated: false }
}

async function change(session: Session, options: { patch: boolean; reverse: boolean }) {
  const { patch, reverse } = options
  const oldText = reverse ? newLine : oldLine
  const newText = reverse ? oldLine : newLine
  const sdk = session.os?.fs
  if (sdk) {
    const { file, text } = await sdk.readText({ path: source, startLine: lines[0]!, lineCount: 1 })
    assert.equal(text, `${oldText}\n`)
    if (!patch) {
      assert.equal((await sdk.edit({ file, newText, oldText })).status, 'committed')
      return
    }
    const diff = targets
      .map((file, i) => {
        const name = path.basename(file)
        return (
          `--- a/${name}\n+++ b/${name}\n@@ -${lines[i]},1 +${lines[i]},1 @@\n` +
          `-${oldText}\n+${newText}\n`
        )
      })
      .join('')
    const result = await sdk.applyPatch({ ifVersion: file.version, patch: diff, path: root })
    assert.equal(result.status, 'committed')
    assert.deepEqual([...result.paths].sort(), targets)
    return
  }
  for (const file of patch ? targets : [source]) {
    const name = path.join(session.dir, path.basename(file))
    const text = await fs.readFile(name, 'utf8')
    assert.ok(text.includes(`${oldText}\n`))
    await fs.writeFile(name, text.replace(`${oldText}\n`, `${newText}\n`))
  }
}

async function checkFiles(session: Session, changed: number) {
  for (const [index, file] of targets.entries()) {
    const data = session.os
      ? await session.os.fs.readFile({ path: file })
      : await fs.readFile(path.join(session.dir, path.basename(file)))
    const original = files[file]!
    if (index < changed) {
      const text = original.toString().split('\n')
      text[lines[index]! - 1] = newLine
      assert.equal(Buffer.compare(data, Buffer.from(text.join('\n'))), 0)
    } else assert.equal(Buffer.compare(data, original), 0)
  }
}

async function temporary(session: Session) {
  const sdk = session.os?.fs
  const file = `${sdk ? root : session.dir}/output.tmp`
  const to = `${file}.zig`
  const data = input.subarray(0, length)
  const tail = input.subarray(length)
  if (sdk) {
    assert.equal((await sdk.writeFile({ data, mode: 'create', path: file })).status, 'committed')
    await sdk.appendFile({ data: tail, path: file })
    await sdk.rename({ path: file, to })
    const result = await sdk.readFile({ path: to })
    await sdk.rm({ path: to })
    return result
  }
  await fs.writeFile(file, data, { flag: 'wx' })
  await fs.appendFile(file, tail)
  await fs.rename(file, to)
  const result = await fs.readFile(to)
  await fs.unlink(to)
  return result
}

async function reads(session: Session, options: Batch & { handle: boolean; reuse?: boolean }) {
  const { count, handle, warm } = options
  const sdk = session.os?.fs
  const name = `${session.dir}/run.zig`
  const local = handle && !sdk && !session.memory ? await fs.open(name) : undefined
  const remote = handle && sdk ? await sdk.open({ path: source }) : undefined
  try {
    const dest = options.reuse ? Buffer.allocUnsafe(length) : undefined
    for (let i = 0; i < count; i++) {
      const offset = handle ? (7919 * i) % (input.length - length + 1) : 0
      const size = handle ? length : input.length
      const bytes = await (async () => {
        if (dest && session.memory) {
          dest.set(session.memory.subarray(offset, offset + size))
          return dest
        }
        if (dest && remote) {
          const n = await remote.readInto({ buffer: dest, offset: BigInt(offset) })
          assert.equal(n, size)
          return dest
        }
        if (session.memory) return session.memory.slice(offset, offset + size)
        if (remote) return remote.read({ length, offset: BigInt(offset) })
        if (sdk) return sdk.readFile({ path: source })
        if (!local) return fs.readFile(name)
        const data = dest ?? Buffer.allocUnsafe(length)
        const result = await local.read(data, 0, length, offset)
        if (dest) {
          assert.equal(result.bytesRead, size)
          return dest
        }
        return data.subarray(0, result.bytesRead)
      })()
      assert.equal(bytes.length, size)
      assert.equal(bytes[0], input[offset])
      assert.equal(bytes[size - 1], input[offset + size - 1])
      if (warm) assert.equal(Buffer.compare(bytes, input.subarray(offset, offset + size)), 0)
    }
  } finally {
    await local?.close()
    await remote?.close()
  }
}

async function searches(
  session: Session,
  options: { count: number; grep: boolean; warm: boolean },
) {
  const { count, grep, warm } = options
  for (let i = 0; i < count; i++) {
    const result = await scan(session, grep)
    assert.equal(result.truncated, false)
    if (grep && 'matches' in result) {
      assert.equal(result.matches.length, expected.length)
      if (warm) {
        const sorted = [...result.matches].sort((a, b) => a.path.localeCompare(b.path, 'en'))
        assert.deepEqual(sorted, expected)
      }
    } else {
      assert.equal(grep, false)
      assert.ok('paths' in result)
      assert.equal(result.paths.length, zig.length)
      if (warm) assert.deepEqual([...result.paths].sort(), zig)
    }
  }
}

type Batch = { count: number; warm: boolean }
type Work = { bytes: number; count: number; run(session: Session, batch: Batch): Promise<void> }

async function workloads(fleet: readonly Session[], sample: Sample) {
  const rows: Row[] = []
  async function measure(workload: string, options: Work) {
    const count = Math.ceil(options.count / fleet.length)
    for (const session of fleet) await options.run(session, { count, warm: true })
    const operations = count * fleet.length
    const before = process.cpuUsage()
    const start = process.hrtime.bigint()
    for (const session of fleet) await options.run(session, { count, warm: false })
    const wall_ns = Number(process.hrtime.bigint() - start)
    const cpu = process.cpuUsage(before)
    rows.push({
      ...sample,
      workload,
      operations,
      bytes: options.bytes * operations,
      wall_ns,
      cpu_us: cpu.user + cpu.system,
      rss_bytes: process.memoryUsage.rss(),
      peak_bytes: process.resourceUsage().maxRSS * 1024,
    })
  }
  // Isolate peak RSS from the full-file workload in a fresh sample process.
  const mode = process.argv[6]
  if (mode === 'reuse' || mode === 'owned' || mode === 'warm-reuse' || mode === 'warm-owned') {
    if (mode.startsWith('warm-'))
      await measure('read', {
        bytes: input.length,
        count: 500,
        run: (session, batch) => reads(session, { ...batch, handle: false }),
      })
    await measure(mode, {
      bytes: length,
      count: 500,
      run: (session, batch) => reads(session, { ...batch, handle: true, reuse: mode.endsWith('reuse') }),
    })
    return rows
  }
  for (const handle of [false, true]) {
    await measure(handle ? 'handle' : 'read', {
      bytes: handle ? length : input.length,
      count: 500,
      run: (session, batch) => reads(session, { ...batch, handle }),
    })
  }
  if (sample.backend === 'memory') return rows
  for (const grep of [false, true]) {
    await measure(grep ? 'grep' : 'glob', {
      bytes: grep ? total : 0,
      count: 50,
      run: (session, batch) => searches(session, { ...batch, grep }),
    })
  }
  for (const patch of [false, true]) {
    await measure(patch ? 'patch' : 'edit', {
      bytes: 2 * (patch ? 2 : 1) * (oldLine + newLine).length,
      count: 50,
      async run(session, batch) {
        for (let i = 0; i < batch.count; i++) {
          await change(session, { patch, reverse: false })
          if (batch.warm) await checkFiles(session, patch ? 2 : 1)
          await change(session, { patch, reverse: true })
        }
      },
    })
  }
  await measure('temporary', {
    bytes: input.length * 2,
    count: 50,
    async run(session, batch) {
      for (let i = 0; i < batch.count; i++)
        assert.equal(Buffer.compare(await temporary(session), input), 0)
    },
  })
  return rows
}

async function worker(backend: string, options: { sessions: number; round: number }) {
  const fleet: Session[] = []
  const scratch = backend === 'node' ? await fs.mkdtemp(path.join(os.tmpdir(), 'files-tools-')) : ''
  const before = process.cpuUsage()
  const start = process.hrtime.bigint()
  const wasm = backend === 'zembed' ? await fs.readFile('zig-out/bin/zembed-fs.wasm') : undefined
  try {
    if (wasm) {
      const { Os } = await import('../bindings/ts/dist/lite/index.js')
      const programs = await import('../bindings/ts/dist/programs/index.js')
      const module = await WebAssembly.compile(wasm)
      for (let i = 0; i < options.sessions; i++) {
        const os = await Os.create({ files, programs: [programs.fs({ module })] })
        fleet.push({ dir: root, os })
      }
    } else {
      for (let i = 0; i < options.sessions; i++) {
        const dir = path.resolve(scratch, String(i))
        if (backend === 'memory') {
          fleet.push({ dir, memory: new Uint8Array(input) })
          continue
        }
        assert.equal(backend, 'node')
        await fs.mkdir(`${dir}/cell`, { recursive: true })
        for (const name of names) await fs.writeFile(`${dir}/${name}`, files[`${root}/${name}`]!)
        fleet.push({ dir })
      }
    }
    const wall_ns = Number(process.hrtime.bigint() - start)
    const cpu = process.cpuUsage(before)
    const sample = {
      backend,
      ...options,
      sha256: digest,
      ...(wasm && { wasm_sha256: crypto.createHash('sha256').update(wasm).digest('hex') }),
      seeded_bytes: process.memoryUsage.rss(),
    }
    const rows: Row[] = []
    if (backend !== 'memory')
      rows.push({
        ...sample,
        workload: 'seed',
        operations: options.sessions,
        bytes: total * options.sessions,
        wall_ns,
        cpu_us: cpu.user + cpu.system,
        rss_bytes: sample.seeded_bytes,
        peak_bytes: process.resourceUsage().maxRSS * 1024,
      })
    rows.push(...(await workloads(fleet, sample)))
    if (backend !== 'memory')
      for (const session of fleet) await checkFiles(session, 0)
    process.stdout.write(JSON.stringify(rows))
  } finally {
    for (const session of fleet) await session.os?.close()
    if (scratch) await fs.rm(scratch, { recursive: true })
  }
}

async function driver() {
  const rounds = Number(process.argv[2] ?? 1)
  const backends =
    process.argv[3] === 'controls' ? ['node', 'memory'] : ['zembed', 'node', 'memory']
  assert.ok(Number.isInteger(rounds))
  assert.ok(rounds > 0)
  assert.ok(rounds <= 100)
  const values = new Map<string, number[]>()
  const hashes = new Set<string>()
  function record(key: string, value: number) {
    const group = values.get(key) ?? []
    group.push(value)
    values.set(key, group)
  }
  for (let round = 1; round <= rounds; round++) {
    for (const sessions of [1, 10, 50])
      for (const backend of backends) {
        const output = child.execFileSync(
          process.execPath,
          [
            ...process.execArgv,
            import.meta.filename,
            'sample',
            backend,
            String(sessions),
            String(round),
          ],
          { encoding: 'utf8', timeout: 120_000 },
        )
        const rows: Row[] = JSON.parse(output)
        for (const row of rows) {
          assert.equal(row.sha256, digest)
          if (row.wasm_sha256) hashes.add(row.wasm_sha256)
          assert.ok(hashes.size <= 1, 'Wasm changed between samples')
          process.stdout.write(`${JSON.stringify(row)}\n`)
          const key = `${backend}: files-${row.workload}-${sessions}`
          record(`${key}-wall`, row.wall_ns / row.operations)
          record(`${key}-cpu`, (row.cpu_us * 1000) / row.operations)
        }
        record(`${backend}: files-${sessions}-rss`, rows.at(-1)!.peak_bytes)
        record(`${backend}: files-${sessions}-seeded-rss`, rows[0]!.seeded_bytes)
      }
    backends.push(backends.shift()!)
  }
  const lines = Array.from(values, ([key, group]) => {
    group.sort((a, b) => a - b)
    const median = (group[Math.floor((rounds - 1) / 2)]! + group[Math.floor(rounds / 2)]!) / 2
    const p95 = group[Math.ceil(0.95 * rounds) - 1]!
    const unit = key.endsWith('-rss') ? 'B' : 'ns'
    return `${key} ${Math.round(median)}${unit}\n${key}-p95 ${Math.round(p95)}${unit}\n`
  }).join('')
  if (process.env.UPHILL_METRICS) await fs.appendFile(process.env.UPHILL_METRICS, lines)
  else process.stderr.write(lines)
}

if (process.argv[2] === 'sample') {
  await worker(process.argv[3]!, {
    sessions: Number(process.argv[4]),
    round: Number(process.argv[5]),
  })
} else await driver()
