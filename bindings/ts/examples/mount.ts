/** Recover the original create after another owner changes the file. @module */
import * as Assert from 'node:assert/strict'
import { DatabaseSync } from 'node:sqlite'
import { Mount, Os } from 'zembed/lite'
import { fs, python, sh } from 'zembed/programs'
import { binding, worker } from './worker.js'

const db = new DatabaseSync(':memory:')

try {
  const decoder = new TextDecoder()
  const encoder = new TextEncoder()
  const grants = { maxBytes: 1024, read: true, write: true }
  await using os = await Os.create({
    mounts: { '/w': { binding, grants, worker: worker(db) } },
    programs: [fs()],
  })

  const request = { bytes: encoder.encode('AB'), id: 'b', op: 'create', path: '/w/log' } as const
  const session = await os.mount()

  await session.execute(request)
  await Assert.rejects(session.execute({ ...request, id: 'new' }), new Mount.MountError('conflict'))

  const peer = await os.mount()
  await Assert.rejects(session.execute(request), new Mount.MountError('fenced'))

  // The same request ID returns the original reply, not the latest file contents.
  await peer.execute({ ...request, bytes: encoder.encode('C'), id: 'c', op: 'append' })
  const original = await peer.execute(request)
  const current = await peer.execute({
    bytes: new Uint8Array(),
    id: 'read',
    op: 'read',
    path: '/w/log',
  })

  const reader = await os.scope({ mount: { maxBytes: 1024, read: true } }).mount()
  await Assert.rejects(reader.execute(request), new Mount.MountError('denied'))

  const saved = decoder.decode(original.bytes)
  const live = decoder.decode(current.bytes)
  console.log(`saved ${saved}, current ${live}, fenced, denied`)
} finally {
  db.close()
}

await livePython()

type Schedule = { calls: string[]; loseWrite?: Mount.MountError }

function peerWorker(db: DatabaseSync, schedule: Schedule): Mount.Worker {
  const decoder = new TextDecoder()
  const journal = worker(db)

  return {
    ...journal,
    async execute(epoch, request) {
      schedule.calls.push(`${epoch}:${request.op}:${decoder.decode(request.bytes)}`)

      try {
        const reply = await journal.execute(epoch, request)
        if (schedule.loseWrite && request.bytes.length) throw schedule.loseWrite

        // A peer appends B after truncation but before Python writes its bytes.
        if (request.op === 'replace' && !reply.bytes.length)
          db.prepare(`UPDATE files SET bytes=x'42',revision=revision+1 WHERE path=?`).run(
            request.path,
          )

        return reply
      } catch (error) {
        // The read observed absence, but the peer creates B before Python resumes.
        if (
          epoch === 1 &&
          request.op === 'read' &&
          error instanceof Mount.MountError &&
          error.code === 'not-found'
        )
          db.prepare(`INSERT INTO files VALUES(?,x'42',1)`).run(request.path)

        throw error
      }
    },
  }
}

async function livePython() {
  using db = new DatabaseSync(':memory:')
  const decoder = new TextDecoder()
  const grants = { maxBytes: 1024, read: true, write: true }
  const schedule: Schedule = { calls: [] }
  const { calls } = schedule

  await using os = await Os.create({
    mounts: { '/w': { binding, grants, worker: peerWorker(db, schedule) } },
    programs: [fs(), sh(), python()],
  })
  const reader = os.scope({ mount: { maxBytes: 1024, read: true } })
  const write = `python -c "open('/w/log','w').write('ab')"`

  const epoch = () => db.prepare('SELECT epoch FROM owner').get()?.epoch
  const file = () =>
    db.prepare(`SELECT CAST(bytes AS TEXT) AS text, revision FROM files WHERE path='/w/log'`).get()

  const denied = await reader.sh.exec({ source: write })

  Assert.equal(denied.exitCode, 1)
  Assert.equal(decoder.decode(denied.stderr), 'PermissionError\n')

  const local = await os.sh.exec({ source: `python -c "open('log','w').write('P')"; cat log` })

  Assert.equal(decoder.decode(local.stdout), 'P')
  Assert.equal(epoch(), 0)
  Assert.deepEqual(calls, [])

  await Assert.rejects(
    os.sh.exec({ source: `${write}; printf X >> /w/log` }),
    new Mount.MountError('conflict'),
  )

  Assert.equal(epoch(), 1)
  Assert.deepEqual(calls, ['1:read:', '1:create:'])
  Assert.deepEqual({ ...file() }, { revision: 1, text: 'B' })

  db.exec(`DELETE FROM files WHERE path='/w/log'`)
  const created = await os.sh.exec({ source: write })

  Assert.equal(created.exitCode, 0)
  Assert.equal(epoch(), 2)
  Assert.deepEqual(calls.slice(2), ['2:read:', '2:create:', '2:append:ab'])
  Assert.deepEqual({ ...file() }, { revision: 2, text: 'ab' })

  const result = await os.sh.exec({
    source:
      `printf A >> /w/log; ${write}; cat /w/log; ` +
      `python3 -c "open('/w/log','a').write('c')\nprint(open('/w/log').read())"; cat /w/log log`,
  })
  const output = decoder.decode(result.stdout)

  Assert.equal(result.exitCode, 0)
  Assert.equal(decoder.decode(result.stderr), '')
  Assert.equal(output, 'BabBabc\nBabcP')
  Assert.equal(epoch(), 3)
  Assert.deepEqual(calls.slice(5), [
    '3:append:A',
    '3:read:',
    '3:replace:',
    '3:append:ab',
    '3:read:',
    '3:append:',
    '3:append:c',
    '3:read:',
    '3:read:',
  ])
  Assert.deepEqual({ ...file() }, { revision: 8, text: 'Babc' })

  // The worker commits d but loses the reply. The shell must stop before it appends X.
  schedule.loseWrite = new Mount.MountError('unavailable')
  await Assert.rejects(
    os.sh.exec({ source: `python -c "open('/w/log','a').write('d')"; printf X >> /w/log` }),
    schedule.loseWrite,
  )
  const final = file()

  Assert.equal(epoch(), 4)
  Assert.deepEqual(calls.slice(14), ['4:append:', '4:append:d'])
  Assert.deepEqual({ ...final }, { revision: 10, text: 'Babcd' })

  console.log(
    `${output}\n${final?.text}@${final?.revision}, ${epoch()} claims, ${calls.length} calls`,
  )
}
