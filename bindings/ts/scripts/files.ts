/**
 * Measure owned Wasm range reads and versioned edits through the public SDK. A 64 KiB read or
 * replace fails the run when it costs more than a few plain copies of 64 KiB in the same process.
 * A probe sandbox first fails the run when a small file call crosses as JSON or a whole read
 * copies its bytes twice.
 * @module
 */
import * as assert from 'node:assert/strict'
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/tools'

const encoder = new TextEncoder()
const rounds = 4096
const samples = 7
const medians = new Map<string, number>()

// One probe sandbox counts the core's export calls and the bytes each asks the core to
// allocate. Small file calls must cross as binary calls, never as JSON, and a whole read of
// 8 MiB must make one span call without staging the file in the core's memory.
{
  const calls = new Map<string, number>()
  let reserved = 0
  const instantiate = WebAssembly.instantiate
  type Exported = WebAssembly.ExportValue
  const count = (name: string, value: Exported): Exported => {
    if (typeof value !== 'function') return value
    return (...input: number[]) => {
      calls.set(name, (calls.get(name) ?? 0) + 1)
      if (name === 'zembed_alloc' || name === 'zembed_sink_reserve') reserved += input.at(-1)!
      return (value as (...input: number[]) => unknown)(...input)
    }
  }
  WebAssembly.instantiate = (async (module: WebAssembly.Module, imports) => {
    const instance = await instantiate(module, imports)
    const entries = Object.entries(instance.exports).map(([name, value]) => [
      name,
      count(name, value),
    ])
    return { exports: Object.fromEntries(entries) }
  }) as typeof WebAssembly.instantiate
  const size = 8 << 20
  const large = new Uint8Array(size)
  for (let i = 0; i < size / 64; i++) encoder.encodeInto(line(i), large.subarray(i * 64))
  const probe = await (async () => {
    try {
      return await Sandbox.create({ files: { '/work/big': large }, tools: [fs()] })
    } finally {
      WebAssembly.instantiate = instantiate
    }
  })()
  await using os = probe
  const small = encoder.encode('small')
  calls.clear()
  await os.fs.writeFile('small', small)
  await os.fs.writeFile('text', 'small')
  await os.fs.appendFile('small', small)
  await os.fs.readFile('small')
  await os.fs.readFile('big', { range: { length: 64, offset: 64n } })
  await os.fs.stat('small')
  await os.fs.lstat('small')
  await os.fs.readdir('.')
  const bridged = [...calls.keys()].filter((name) => /^zembed_(sandbox|wasm)_fs/.test(name))
  assert.deepEqual(bridged.sort(), [
    'zembed_sandbox_fs_readdir',
    'zembed_sandbox_fs_stat',
    'zembed_sandbox_fs_write',
    'zembed_wasm_fs_read',
    'zembed_wasm_fs_write',
  ])
  calls.clear()
  reserved = 0
  const before = process.memoryUsage().arrayBuffers
  const whole = await os.fs.readFile('big')
  const after = process.memoryUsage().arrayBuffers
  assert.equal(whole.length, size)
  assert.equal(whole.buffer.byteLength, size)
  assert.equal(whole[size - 1], 10)
  assert.deepEqual(
    [...calls.entries()].filter(([name]) => name.includes('_fs')),
    [['zembed_wasm_fs_read', 1]],
  )
  assert.ok(reserved < 4096, `a whole read reserved ${reserved} bytes in the core`)
  // One copy adds the result's bytes. A second copy outside the core adds as many again.
  assert.ok(after - before < size * 1.5, `a whole read added ${after - before} bytes`)
}

function line(index: number) {
  return `A${index.toString(16).padStart(8, '0')}${'x'.repeat(54)}\n`
}

function report(times: number[], options: { op: string; size: number }) {
  const median = times.sort((a, b) => a - b)[Math.floor(samples / 2)]!
  process.stdout.write(`${options.size / 1024} KiB ${options.op} ${median.toFixed(1)} ns/op\n`)
  medians.set(`${options.size / 1024} KiB ${options.op}`, median)
}

for (const size of [64 << 10, 8 << 20]) {
  const source = new Uint8Array(size)
  for (let i = 0; i < size / 64; i++) encoder.encodeInto(line(i), source.subarray(i * 64))
  await using os = await Sandbox.create({
    files: { '/work/log': source },
    tools: [fs()],
  })
  const path = 'log'
  const window = { lineCount: 1, startLine: size / 64 - 1 }
  const data = source.subarray(0, 64)
  const expected = line(window.startLine - 1)
  const ops = [
    'read-64',
    'read-64k',
    'copy-64k',
    'read-line',
    'read-edit',
    'resize-first',
    'append-stream',
  ]
  for (const op of ops) {
    const times: number[] = []
    for (let sample = 0; sample <= samples; sample++) {
      const start = performance.now()
      for (let n = 0; n < rounds; n++) {
        if (op === 'read-64' || op === 'read-64k' || op === 'copy-64k') {
          const length = op === 'read-64' ? 64 : 64 << 10
          const offset = ((n * 7919) % (size / length)) * length
          const bytes =
            op === 'copy-64k'
              ? source.slice(offset, offset + length)
              : await os.fs.readFile(path, { range: { length, offset: BigInt(offset) } })
          if (!sample) assert.deepEqual(bytes, source.subarray(offset, offset + length))
          if (bytes.length !== length || bytes[0] !== 65 || bytes[length - 1] !== 10)
            throw Error(op)
        } else if (op === 'read-line') {
          if ((await os.fs.readText(path, window)).text !== expected) throw Error(op)
        } else if (op === 'read-edit' || op === 'resize-first') {
          const other = op === 'read-edit' ? 'B' : 'BB'
          const { file } = await os.fs.readText(
            path,
            op === 'read-edit' ? window : { lineCount: 1 },
          )
          const newText = n % 2 ? 'A' : other
          const oldText = n % 2 ? other : 'A'
          if ((await os.fs.edit(file, { newText, oldText })).status !== 'committed') throw Error(op)
        } else if ((await os.fs.appendFile(path, data)).status !== 'committed') throw Error(op)
      }
      if (sample) times.push(((performance.now() - start) * 1e6) / rounds)
    }
    report(times, { op, size })
  }
  const offset = BigInt(size + (samples + 1) * rounds * 64 - 64)
  assert.deepEqual(await os.fs.readFile(path, { range: { length: 64, offset } }), data)

  // Keep large batches long enough to distinguish a faster copy from a deferred index.
  const count = Math.min(1024, (128 << 20) / size)
  const decoder = new TextDecoder()
  const penultimate = source.subarray(size - 128, size - 64)
  for (const op of ['replace-ascii', 'replace-line', 'replace-utf8', 'replace-invalid']) {
    if (op === 'replace-utf8') {
      const scalar = encoder.encode('🐈')
      for (let at = 16; at < size; at += 64) source.set(scalar, at)
    }
    if (op === 'replace-invalid') source[size - 2] = 255

    const times: number[] = []
    for (let sample = 0; sample <= samples; sample++) {
      const start = performance.now()
      for (let i = 0; i < count; i++) {
        penultimate[0] = penultimate[0]! ^ 1
        const result = await os.fs.writeFile(path, source, { mode: 'replace' })
        assert.equal(result.status, 'committed')
        if (op === 'replace-ascii') continue
        try {
          const read = await os.fs.readText(path, window)
          assert.notEqual(op, 'replace-invalid')
          assert.equal(read.text, decoder.decode(penultimate))
        } catch (error) {
          if (
            op !== 'replace-invalid' ||
            !(error instanceof Sandbox.HostError) ||
            error.code !== 'invalid-text'
          )
            throw error
        }
      }
      if (sample) times.push(((performance.now() - start) * 1e6) / count)
      assert.deepEqual(await os.fs.readFile(path), source)
    }
    report(times, { op, size })
  }
}

// The bridge copies each side once, so a read or a replace stays near one plain copy. A JSON
// detour or a defensive copy per call crosses these bounds.
const copy = medians.get('64 KiB copy-64k')!
for (const [op, bound] of [
  ['64 KiB read-64k', 3],
  ['64 KiB replace-ascii', 1.5],
] as const) {
  const ratio = medians.get(op)! / copy
  assert.ok(ratio <= bound, `${op} costs ${ratio.toFixed(2)} copies of 64 KiB, above ${bound}`)
}
