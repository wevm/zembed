/** Recover the original create after another owner changes the file. @module */
import * as Assert from 'node:assert/strict'
import { DatabaseSync } from 'node:sqlite'
import { Mount, Os } from 'zembed/lite'
import { fs } from 'zembed/programs'
import { binding, worker } from './worker.js'

const db = new DatabaseSync(':memory:')
try {
  const grants = { maxBytes: 1024, read: true, write: true }
  const workspace = { binding, grants, worker: worker(db) }
  await using os = await Os.create({
    mounts: { '/w': workspace },
    programs: [fs()],
  })
  const encoder = new TextEncoder()
  const request = { bytes: encoder.encode('AB'), id: 'b', op: 'create', path: '/w/log' } as const
  const session = await os.mount()
  await session.execute(request)
  await Assert.rejects(session.execute({ ...request, id: 'new' }), new Mount.MountError('conflict'))
  const peer = await os.mount()
  await Assert.rejects(session.execute(request), new Mount.MountError('fenced'))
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
  const decoder = new TextDecoder()
  const saved = decoder.decode(original.bytes)
  const live = decoder.decode(current.bytes)
  console.log(`saved ${saved}, current ${live}, fenced, denied`)
} finally {
  db.close()
}
