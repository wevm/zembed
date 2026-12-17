/**
 * Run `node tests/sdk/net-crash.ts [cut]` after the SDK build. Each cut kills a worker process
 * around one fetch hop of a named run: after the claim and before the send, after the send,
 * and after the saved reply but before the guest reads it. A second owner reruns the same name
 * over the same SQLite store and must never send the hop again.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Sandbox } from '../../bindings/ts/dist/index.js'
import { sqlite } from '../../bindings/ts/dist/stores/index.js'
import { javascript, network } from '../../bindings/ts/dist/tools/index.js'

const cuts = ['dispatch', 'send', 'receipt'] as const
type Cut = (typeof cuts)[number]
const source = `text(await fetch('https://api.example.org/price')
  .then((r) => r.text(), (e) => e.cause.message))`

function open(dir: string, cut?: Cut) {
  const db = new DatabaseSync(path.join(dir, 'store.db'))
  const store = sqlite(db, { key: fs.readFileSync(path.join(dir, 'key')) })
  let commits = 0
  return {
    db,
    // Receipts commit on the machine's own head: creation, the claim, then the reply. Dying
    // right after the reply commits hides it from the guest.
    store: {
      ...store,
      async compareExchange(options: Parameters<typeof store.compareExchange>[0]) {
        const result = await store.compareExchange(options)
        if (options.id === 'default' && result.status === 'stored' && ++commits === 3)
          if (cut === 'receipt') process.kill(process.pid, 'SIGKILL')
        return result
      },
    },
  }
}

function options(dir: string, store: Sandbox.Store, cut?: Cut) {
  return {
    permissions: { net: ['api.example.org'] },
    store,
    tools: [
      javascript({ lib: ['web'] }),
      network({
        async transport(request: Request) {
          if (cut === 'dispatch') process.kill(process.pid, 'SIGKILL')
          // The request leaves the host before the transport records it.
          fs.appendFileSync(path.join(dir, 'sent'), `${request.url}\n`, { flush: true })
          if (cut === 'send') process.kill(process.pid, 'SIGKILL')
          return new Response('21')
        },
      }),
    ],
  }
}

async function worker(dir: string, cut: Cut) {
  const { store } = open(dir, cut)
  await using sandbox = await Sandbox.create(options(dir, store, cut))
  await sandbox.js.exec(source, { id: 'job-1' })
  assert.fail('The cut must kill the worker.')
}

async function check(cut: Cut) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'zembed-net-crash-'))
  try {
    fs.writeFileSync(path.join(dir, 'key'), crypto.getRandomValues(new Uint8Array(32)))
    fs.writeFileSync(path.join(dir, 'sent'), '')
    const run = child.spawnSync(process.execPath, [import.meta.filename, cut, dir], {
      encoding: 'utf8',
      env: { ...process.env, ZEMBED_CRASH_WORKER: '1' },
      timeout: 10_000,
    })
    assert.ifError(run.error)
    assert.equal(run.signal, 'SIGKILL', run.stderr)
    const before = fs.readFileSync(path.join(dir, 'sent'), 'utf8')
    assert.equal(before, cut === 'dispatch' ? '' : 'https://api.example.org/price\n')
    // A new owner takes over the store and reruns the same name.
    const { db, store } = open(dir)
    try {
      await using sandbox = await Sandbox.restore(options(dir, store))
      const result = await sandbox.js.exec(source, { id: 'job-1' })
      const text = cut === 'receipt' ? '21' : 'Uncertain'
      assert.deepEqual(result.output, [{ text, type: 'text' }])
      assert.equal(fs.readFileSync(path.join(dir, 'sent'), 'utf8'), before)
      process.stdout.write(`${cut}: ${text}, sends=${before.split('\n').length - 1}\n`)
    } finally {
      db.close()
    }
  } finally {
    fs.rmSync(dir, { force: true, recursive: true })
  }
}

const [cut, dir] = process.argv.slice(2) as [Cut | undefined, string | undefined]
if (process.env.ZEMBED_CRASH_WORKER === '1') await worker(dir!, cut!)
else for (const each of cut ? [cut] : cuts) await check(each)
