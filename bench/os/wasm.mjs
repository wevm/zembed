/** Run tests/sdk/examples/programs.zig through the compiled TypeScript SDK. @module */
import assert from 'node:assert/strict'
import * as fs from 'node:fs/promises'
import { Os } from '../../bindings/ts/dist/lite/index.js'
import * as programs from '../../bindings/ts/dist/programs/index.js'

const mode = process.argv[2]
assert(['check', '1', '10', '50'].includes(mode))
const now = process.hrtime.bigint
const decoder = new TextDecoder('utf-8', { fatal: true })
const [cell, volume, python] = await Promise.all(['cell', 'sh', 'python'].map(async name => {
  const url = new URL(`../../zig-out/bin/zembed-${name}.wasm`, import.meta.url)
  return WebAssembly.compile(await fs.readFile(url))
}))

async function create() {
  return Os.create({
    files: { '/work/input.json': '[31,11]' },
    programs: [
      programs.javascript({ module: cell }),
      programs.fs({ module: volume }),
      programs.sh(),
      programs.python({ module: python }),
    ],
  })
}

function suspend(os) {
  const guest = os.js.spawn({ source: "text(await tools.calculate() + '/' + await tools.read())" })
  try {
    assert.equal(guest.state.pending.length, 1)
    assert.equal(guest.state.pending[0].name, 'calculate')
    return guest.snapshot()
  } finally {
    guest.close()
  }
}

async function run(os) {
  const snapshot = suspend(os)
  const worker = os.scope({ programs: ['fs', 'sh', 'jq', 'sort', 'cat', 'py'] })
  const sorted = await worker.sh.exec({ source: "jq -r '.[]' < input.json | sort -n > numbers" })
  assert.equal(sorted.exitCode, 0)
  assert.equal(sorted.stderr.length + sorted.stdout.length, 0)
  assert.equal(decoder.decode(await worker.fs.readFile({ path: 'numbers' })), '11\n31\n')
  const result = await worker.py.exec({
    source: `total = sum(map(int, open('numbers').read().splitlines()))
with open('log', 'a') as f:
    f.write(str(total))`,
  })
  assert.deepEqual(result, { stdout: '', stderr: '', code: 0 })
  const reader = worker.scope({ permissions: { read: ['/work'] } })
  const receipt = await reader.sh.exec({ source: 'cat log' })
  assert.equal(receipt.exitCode, 0)
  assert.equal(receipt.stderr.length, 0)
  const value = decoder.decode(receipt.stdout)
  assert.equal(value, '42')
  const peer = await os.fs.appendFile({ data: 'B', path: 'log' })
  assert.equal(peer.status, 'committed')

  const start = now()
  const restored = os.js.restore({ snapshot })
  try {
    assert.equal(restored.state.events.length, 0)
    assert.equal(restored.state.pending.length, 1)
    const pending = restored.state.pending[0]
    assert.equal(pending.name, 'calculate')
    const next = restored.resolve({ id: pending.id, value: JSON.parse(value) })
    assert.equal(next.pending.length, 1)
    const read = next.pending[0]
    assert.equal(read.name, 'read')
    const current = decoder.decode(await reader.fs.readFile({ path: 'log' }))
    const final = restored.resolve({ id: read.id, value: current })
    assert.equal(final.events.length, 1)
    const answer = final.events[0].text
    assert.equal(final.status, 'done')
    assert.equal(answer, '42/42B')
    const resume = now() - start
    return { answer, bytes: snapshot.byteLength, resume }
  } finally {
    restored.close()
  }
}

async function check(os) {
  await run(os)
  const reader = os.scope({ permissions: { read: ['/work'] } })
  const denied = { name: 'Os.HostError', code: 'denied' }
  const restricted = os.scope({ programs: ['fs', 'sh'] })
  await assert.rejects(restricted.sh.exec({ source: 'cat log' }), denied)
  await assert.rejects(reader.sh.exec({ source: 'cat input.json >> log' }), denied)
  await assert.rejects(os.sh.exec({ source: 'cat /etc/hosts' }), denied)
  await assert.rejects(os.sh.exec({ source: '/bin/echo hi' }), { code: 'unsupported' })
  const sources = ["open('/etc/hosts').read()", "open('log', 'a').write('X')"]
  for (const source of sources) {
    const result = await reader.py.exec({ source })
    assert.notEqual(result.code, 0)
    assert.match(result.stderr, /PermissionError/)
  }
  assert.equal(decoder.decode(await os.fs.readFile({ path: 'log' })), '42B')
  const guest = await os.js.exec({
    source: 'text([typeof process,typeof require,typeof fetch].join())',
  })
  assert.equal(guest.status, 'exited')
  assert.equal(guest.output[0].text, 'undefined,undefined,undefined')
}

async function pass(fleet, count) {
  const cold = fleet.length === 0
  let bytes = 0
  let resume = 0n
  let answer
  const cpu = process.cpuUsage()
  const start = now()
  if (cold) {
    for (let i = 0; i < count; i++) fleet.push(await create())
  }
  for (const os of fleet) {
    if (!cold) {
      const reset = await os.fs.writeFile({ data: '', mode: 'replace', path: 'log' })
      assert.equal(reset.status, 'committed')
    }
    const result = await run(os)
    bytes += result.bytes
    resume += result.resume
    answer = result.answer
  }
  const wall = now() - start
  const { system, user } = process.cpuUsage(cpu)
  const peak = process.resourceUsage().maxRSS * 1024
  process.stdout.write([wall, (system + user) * 1000, resume, peak, bytes, answer].join(',') + '\n')
}

const fleet = []
try {
  if (mode === 'check') {
    fleet.push(await create())
    await check(fleet[0])
    process.stdout.write('ok\n')
  } else {
    await pass(fleet, Number(mode))
    await pass(fleet, Number(mode))
  }
} finally {
  for (const os of fleet) await os.close()
}
