/** Kill a coding agent across durable claims, provider effects and acknowledgments. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import * as Brain from '../../bindings/ts/examples/brain.ts'
import * as Journal from '../../bindings/ts/examples/support/Journal.ts'
import { Runtime } from '../../bindings/ts/src/index.ts'
import * as Stores from '../../bindings/ts/src/stores/index.ts'
import { sh } from '../../bindings/ts/src/tools/index.ts'

const source = 'const port = Number("0") || 3000'
const patch = { oldText: '|| 3000', newText: '?? 3000' }
const fixed = source.replace(patch.oldText, patch.newText)
const base = 'release-1'
const tenant = 'orders'
const id = 'repair-port'
const cuts = ['ready', 'claimed', 'sent', 'test', 'answered', 'model', 'edit', 'result']

async function run(dir: string, keys: Buffer, cut?: string) {
  const kill = (at: string) => {
    if (cut === at) process.kill(process.pid, 'SIGKILL')
  }
  using brain = new DatabaseSync(path.join(dir, 'brain.db'))
  using services = new DatabaseSync(path.join(dir, 'services.db'))
  const store = Stores.sqlite(brain, { key: keys.subarray(0, 32) })
  const provider = Stores.sqlite(services, { key: keys.subarray(32) })
  const effect = (name: string) =>
    fs.appendFileSync(path.join(dir, 'effects'), name, { flush: true })
  const test = Journal.service(provider, async (request) => {
    assert.deepEqual(Object.keys(request).sort(), ['input', 'operationId'])
    const input = request.input as { base: string; source: string }
    assert.deepEqual(input, { base, source: input.source })
    assert.ok(input.source === source || input.source === fixed)
    const check = child.spawnSync(process.execPath, ['-e', `${input.source}; process.exit(port)`], {
      env: {}, timeout: 5000,
    })
    assert.ifError(check.error)
    assert.equal(check.status, input.source === source ? 3000 % 256 : 0)
    effect('T')
    kill('sent')
    return { value: { passed: check.status === 0, log: 'PORT=0' } }
  })
  const model = Journal.service(provider, async ({ input }) => {
    assert.deepEqual(input, { attempt: 1, log: 'PORT=0', text: source })
    effect('M')
    return { value: patch }
  })
  return await Brain.repair({
    base, id, tenant, ...(cut ? { source } : {}),
    services: { 'ci.test': test, 'model.edit': model },
    store: !cut ? store : {
      ...store,
      async compareExchange(proposal) {
        // Each request commits ready, claimed and answered. A provider has already
        // committed its own receipt when the Brain proposes the third write.
        if (proposal.expected === '2') kill('test')
        if (proposal.expected === '5') kill('model')
        if (proposal.expected === '6') kill('edit')
        const result = await store.compareExchange(proposal)
        assert.equal(result.status, 'stored')
        if (result.token === '1') kill('ready')
        if (result.token === '2') kill('claimed')
        if (result.token === '3') kill('answered')
        if (result.token === '10') kill('result')
        return result
      },
    },
  })
}

async function crash(cut: string) {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'brain-'))
  const keys = crypto.randomBytes(64)
  const effects = path.join(dir.path, 'effects')
  fs.writeFileSync(effects, '')
  const worker = child.spawnSync(process.execPath, [
    ...process.execArgv, import.meta.filename, cut, dir.path,
  ], { input: keys, timeout: 20_000 })
  assert.ifError(worker.error)
  assert.equal(worker.signal, 'SIGKILL', worker.stderr.toString())
  if (cut === 'claimed' || cut === 'sent') {
    await assert.rejects(run(dir.path, keys), { code: 'uncertain' })
    await assert.rejects(run(dir.path, keys), { code: 'uncertain' })
    assert.equal(fs.readFileSync(effects, 'utf8'), cut === 'sent' ? 'T' : '')
  } else {
    // Both connections read ready before either resumes from load. Only a fresh claim
    // authorizes a send, even though the loser's proposed bytes match the winner's.
    const first = run(dir.path, keys)
    if (cut === 'ready') await assert.rejects(run(dir.path, keys), { code: 'ownership-lost' })
    const result = await first
    assert.deepEqual(result, { logs: [], output: [], status: 'ok', stored: {}, value: fixed })
    assert.deepEqual(await run(dir.path, keys), result)
    assert.equal(fs.readFileSync(effects, 'utf8'), 'TMT')
  }
  // Neither a damaged block nor a valid older head under a new generation may restart work.
  using db = new DatabaseSync(path.join(dir.path, 'brain.db'))
  const before = fs.readFileSync(effects, 'utf8')
  await assert.rejects(run(dir.path, crypto.randomBytes(64)), { code: 'corrupt' })
  db.exec('UPDATE zembed_heads SET body=previous')
  await assert.rejects(run(dir.path, keys), { code: 'corrupt' })
  db.exec('UPDATE zembed_heads SET token=token-1; UPDATE zembed_blocks SET data=zeroblob(3)')
  await assert.rejects(run(dir.path, keys), { code: 'corrupt' })
  assert.equal(fs.readFileSync(effects, 'utf8'), before)
  process.stdout.write(`${cut}: ${before || 'no send'}\n`)
}

async function race() {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'hand-'))
  using db = new DatabaseSync(path.join(dir.path, 'test.db'))
  const store = Stores.sqlite(db, { key: crypto.randomBytes(32) })
  const writes: string[] = []
  const service = Journal.service(store, async ({ operationId }) => {
    writes.push(operationId)
    return { message: 'Rejected' }
  })
  const request = { input: { base, source }, operationId: 'test-1' }
  const first = service.execute(request)
  await assert.rejects(service.execute(request), { code: 'ownership-lost' })
  const receipt = await first
  assert.deepEqual(receipt, { answer: { message: 'Rejected' }, operationId: 'test-1' })
  assert.deepEqual(await service.execute(request), receipt)
  assert.deepEqual(await service.lookup(request), receipt)
  await assert.rejects(service.execute({ ...request, input: fixed }), { code: 'mismatch' })
  assert.deepEqual(writes, ['test-1'])
}

// Lose a receipt after its provider commits. The next owner can look it up but cannot send.
async function lostReceipt() {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'receipt-'))
  using db = new DatabaseSync(path.join(dir.path, 'brain.db'))
  using provider = new DatabaseSync(path.join(dir.path, 'provider.db'))
  const store = Stores.sqlite(db, { key: crypto.randomBytes(32) })
  const requests: string[] = []
  const test = Journal.service(Stores.sqlite(provider, { key: crypto.randomBytes(32) }),
    async ({ operationId }) => {
      requests.push(operationId)
      return { value: { passed: true } }
    })
  const run = { base, id, tenant, store, services: { 'ci.test': test, 'model.edit': test } }
  const dropped = {
    ...test,
    async execute(request: Parameters<typeof test.execute>[0]) {
      await test.execute(request)
      throw new Error('Disconnected')
    },
    async lookup(request: Parameters<typeof test.lookup>[0]) {
      const receipt = await test.lookup(request)
      return receipt && { ...receipt, operationId: 'unrelated' }
    },
  }
  const interrupted = { ...run, services: { ...run.services, 'ci.test': dropped } }
  await assert.rejects(Brain.repair({ ...interrupted, source: fixed }), { code: 'uncertain' })
  await assert.rejects(Brain.repair(interrupted), { code: 'mismatch' })
  await assert.rejects(Brain.repair({ ...run, base: 'another' }), { code: 'mismatch' })
  await assert.rejects(Brain.repair({ ...run, source }), { code: 'already-exists' })
  assert.equal((await Brain.repair(run)).value, fixed)
  assert.equal(requests.length, 1)
}

// Send a script's host command to a Hand that runs it as a process. The Brain keeps the wait and
// the Hand keeps the receipt, so a kill loses neither.
async function command(dir: string, keys: Buffer, cut?: string) {
  const kill = (at: string) => {
    if (cut === at) process.kill(process.pid, 'SIGKILL')
  }
  using receipts = new DatabaseSync(path.join(dir, 'hand.db'))
  const hand = Journal.service(Stores.sqlite(receipts, { key: keys.subarray(0, 32) }), async ({ input }) => {
    const { argv } = input as { argv: string[] }
    kill('claimed')
    const { status, stdout } = child.spawnSync(argv[0]!, argv.slice(1), { cwd: dir, encoding: 'utf8' })
    kill('ran')
    return { value: { status, stdout } }
  })
  await using box = await Runtime.create({ tools: [sh()] })
  const file = path.join(dir, 'wait')
  const saved = fs.existsSync(file) && fs.readFileSync(file)
  using script = saved
    ? box.sh.restore({ checkpoint: saved })
    : box.sh.spawn(`node -e "fs.appendFileSync('effects', 'R'); console.log('built')" | tr a-z A-Z`, {
        id: 'turn-7',
      })
  const [call] = (saved ? script.state : (await script.next())!).pending
  assert.ok(call?.type === 'tool')
  // A restored wait names the same operation, which is what lets the Hand find its receipt.
  const operation = path.join(dir, 'operation')
  if (saved) assert.equal(call.operationId, fs.readFileSync(operation, 'utf8'))
  else {
    fs.writeFileSync(operation, call.operationId, { flush: true })
    fs.writeFileSync(file, await script.checkpoint(), { flush: true })
  }
  kill('waiting')
  const { answer } = await hand.execute({ input: call.input, operationId: call.operationId })
  kill('replied')
  assert.ok('value' in answer)
  script.resolve({ id: call.id, value: answer.value })
  await script.next()
  assert.ok(script.result?.status === 'ok')
  return script.result.value
}

async function hand(cut: string) {
  using dir = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'command-'))
  const keys = crypto.randomBytes(64)
  const worker = child.spawnSync(process.execPath, [
    ...process.execArgv, import.meta.filename, cut, dir.path, 'command',
  ], { input: keys, timeout: 20_000 })
  assert.ifError(worker.error)
  assert.equal(worker.signal, 'SIGKILL', worker.stderr.toString())
  const effects = () => {
    const file = path.join(dir.path, 'effects')
    return fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : ''
  }
  // Between the claim and the receipt, only the command's own effects tell whether it ran.
  if (cut === 'claimed' || cut === 'ran') {
    for (let retry = 0; retry < 2; retry++)
      await assert.rejects(command(dir.path, keys), { code: 'uncertain' })
    assert.equal(effects(), cut === 'ran' ? 'R' : '')
  } else {
    const result = { exitCode: 0, stderr: '', stdout: 'BUILT\n' }
    assert.deepEqual(await command(dir.path, keys), result)
    assert.deepEqual(await command(dir.path, keys), result)
    assert.equal(effects(), 'R')
  }
  process.stdout.write(`command ${cut}: ${effects() || 'no run'}\n`)
}

const [cut, dir, mode] = process.argv.slice(2)
if (dir && mode === 'command') await command(dir, fs.readFileSync(0), cut)
else if (dir) await run(dir, fs.readFileSync(0), cut)
else {
  for (const point of cuts) await crash(point)
  for (const point of ['waiting', 'claimed', 'ran', 'replied']) await hand(point)
  await race()
  await lostReceipt()
}
