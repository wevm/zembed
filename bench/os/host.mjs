/** @module Run the trusted, fixed tests/sdk/examples/programs.zig workload on a Linux host. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as vm from 'node:vm'

const count = process.argv[2]
assert.equal(process.argv.length, 3)
assert.ok(['1', '10', '50'].includes(count), 'usage: node bench/os/host.mjs 1|10|50')

// Only these scripts run. Neither a V8 context nor a private directory isolates untrusted code.
const javascript = `(async () => text(await tools.calculate() + '/' + await tools.read()))()`
const pipeline = `jq -r '.[]' < input.json | sort -n > numbers`
const python = `total = sum(map(int, open('numbers').read().splitlines()))
with open('log', 'a') as f:
    f.write(str(total))`
const env = { LC_ALL: 'C', PATH: '/usr/bin:/bin' }
const hz = BigInt(child.execFileSync('/usr/bin/getconf', ['CLK_TCK'], { env, encoding: 'utf8' }))

// Linux reports waited descendants in clock ticks (stat fields 16 and 17), not microseconds.
// Difference the counters once per fleet, not per tool. Node reports its own CPU in microseconds.
function cpu() {
  const stat = fs.readFileSync('/proc/self/stat', 'utf8')
  const fields = stat.slice(stat.lastIndexOf(')') + 2).split(' ')
  const ticks = BigInt(fields[13]) + BigInt(fields[14])
  const { system, user } = process.cpuUsage()
  return BigInt(system + user) * 1000n + ticks * 1_000_000_000n / hz
}

function run(cwd, argv) {
  const result = child.spawnSync(argv[0], argv.slice(1), { cwd, encoding: 'utf8', env })
  if (result.error) throw result.error
  assert.equal(result.stderr, '')
  assert.equal(result.status, 0)
  return result.stdout
}

async function turn(session) {
  const { context, cwd } = session
  const receipt = Promise.withResolvers()
  let state = 'start'
  let answer
  context.tools = {
    calculate() {
      assert.equal(state, 'start')
      state = 'calculate'
      return receipt.promise
    },
    async read() {
      assert.equal(state, 'delivered')
      state = 'read'
      return fs.readFileSync(`${cwd}/log`, 'utf8')
    },
  }
  context.text = value => {
    assert.equal(state, 'read')
    state = 'done'
    answer = value
  }

  // V8 has no live wait snapshot here. Keep the suspended continuation in memory instead.
  const pending = vm.runInContext(javascript, context)
  assert.equal(state, 'calculate')
  run(cwd, ['/bin/sh', '-c', pipeline])
  assert.equal(fs.readFileSync(`${cwd}/numbers`, 'utf8'), '11\n31\n')
  run(cwd, ['/usr/bin/python3', '-I', '-c', python])
  const saved = run(cwd, ['/bin/sh', '-c', 'cat log'])
  assert.equal(saved, '42')
  fs.appendFileSync(`${cwd}/log`, 'B')

  const start = process.hrtime.bigint()
  state = 'delivered'
  receipt.resolve(JSON.parse(saved))
  await pending
  const elapsed = process.hrtime.bigint() - start
  assert.equal(state, 'done')
  assert.equal(answer, '42/42B')
  return elapsed
}

const fleet = []
const directories = []
try {
  for (const cold of [true, false]) {
    let resume = 0n
    const before = cpu()
    const start = process.hrtime.bigint()
    if (cold) {
      for (let i = 0; i < Number(count); i++) {
        const cwd = fs.mkdtempSync('/tmp/zembed-host-')
        directories.push(cwd)
        fs.writeFileSync(`${cwd}/input.json`, '[31,11]')
        fleet.push({ context: vm.createContext(), cwd })
      }
    }
    for (const session of fleet) {
      if (!cold) fs.unlinkSync(`${session.cwd}/log`)
      resume += await turn(session)
    }
    const wall = process.hrtime.bigint() - start
    const used = cpu() - before
    // Node's process high water spans both passes and excludes the child processes.
    const peak = process.resourceUsage().maxRSS * 1024
    process.stdout.write(`${wall},${used},${resume},${peak},0,42/42B\n`)
  }
} finally {
  for (const cwd of directories) fs.rmSync(cwd, { force: true, recursive: true })
}
