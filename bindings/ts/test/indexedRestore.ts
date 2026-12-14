/** Exercise stored Wasm owners through browser crashes and a refused head write. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'
import { indexedDb } from 'zembed/stores'

const name = 'private-files'
const key = Uint8Array.from({ length: 32 }, (_, i) => i + 1)
const first = '/work/a'
const path = '/work/log'
const second = '/work/b'
const permissions = { read: [first, path, second], write: [first, path, second] }
const limits = { fuel: 25_000, memoryBytes: 3 << 20 }

async function refused(action: () => unknown, code: string) {
  try {
    await action()
  } catch (error) {
    if (error instanceof Os.HostError && error.code === code) return
    throw error
  }
  throw new Error(`expected ${code}`)
}

// A unique index rejects the second head after the transaction queues its blocks.
async function barrier(enable: boolean) {
  await new Promise<void>((resolve, reject) => {
    const request = indexedDB.open(name, 1)
    request.onupgradeneeded = () => {
      const heads = request.result.createObjectStore('heads')
      heads.createIndex('token', 'token', { unique: true })
      request.result.createObjectStore('blocks')
    }
    request.onerror = () => reject(request.error)
    request.onsuccess = () => {
      const db = request.result
      const tx = db.transaction('heads', 'readwrite')
      const heads = tx.objectStore('heads')
      if (enable) heads.put({ token: '2' }, 'barrier')
      else heads.delete('barrier')
      tx.oncomplete = () => resolve()
      tx.onabort = () => reject(tx.error)
      db.close()
    }
  })
}

async function review(os: Os.Os<'fs'>) {
  await using branch = await os.fork()
  await branch.fs.writeFile({ data: 'X', mode: 'replace', path: first })
  await branch.fs.writeFile({ data: 'B', mode: 'create', path: second })
  const changes = await branch.diff()
  await branch.fs.writeFile({ data: 'Y', mode: 'replace', path: first })
  if ((await branch.fs.readText({ path: first })).text !== 'Y') throw new Error('lost branch edit')
  if ((await os.fs.readText({ path: first })).text !== 'A') throw new Error('leaked branch edit')
  await refused(() => os.fs.readFile({ path: second }), 'not-found')
  return { changes, request: { sequence: 1, stream: 'apply' } }
}

async function published(os: Os.Os<'fs'>) {
  if ((await os.fs.readText({ path: first })).text !== 'X') throw new Error('lost review')
  if ((await os.fs.readText({ path: second })).text !== 'B') throw new Error('partial review')
}

async function abort(store: indexedDb.Store) {
  await using os = await Os.create({
    files: { [first]: 'A', [path]: 'A' },
    limits,
    permissions,
    programs: [fs()],
    store,
  })
  const proposal = await review(os)
  await refused(() => os.apply(proposal), 'uncertain')
  await refused(() => os.fs.readText({ path: first }), 'ownership-lost')
  if ((await store.load('default'))?.token !== '1') throw new Error('published abort')
}

async function restore(store: indexedDb.Store) {
  const before = await store.load('default')
  if (before?.token !== '1') throw new Error('lost original head')
  await barrier(false)
  await refused(() => Os.restore({ limits, permissions: {}, programs: [fs()], store }), 'denied')
  if ((await store.load('default'))?.token !== '1') throw new Error('denial took ownership')
  await using os = await Os.restore({ limits, permissions, programs: [fs()], store })
  if ((await os.fs.readText({ path: first })).text !== 'A') throw new Error('published abort')
  await refused(() => os.fs.readFile({ path: second }), 'not-found')
  await using next = await Os.restore({ limits, permissions, programs: [fs()], store })
  await refused(() => os.fs.readText({ path }), 'ownership-lost')
  await refused(() => next.scope({ limits: { fuel: 25_001 } }), 'limit')
}

async function commit(store: indexedDb.Store) {
  await using os = await Os.restore({ limits, permissions, programs: [fs()], store })
  const before = await store.load('default')
  if (!before) throw new Error('missing head')
  const proposal = await review(os)
  const result = await os.apply(proposal)
  if (result.status !== 'committed') throw new Error('review refused')
  await published(os)
  if ((await store.load('default'))?.token !== String(BigInt(before.token) + 1n))
    throw new Error('expected one publication')

  // Only this renderer can retain the opaque review across a takeover.
  await using next = await Os.restore({ limits, permissions, programs: [fs()], store })
  const token = (await store.load('default'))?.token
  if ((await next.apply(proposal)).status !== result.status) throw new Error('lost apply receipt')
  if ((await store.load('default'))?.token !== token) throw new Error('republished review')
  await published(next)

  const { file } = await next.fs.readText({ path })
  const edit = { file, newText: 'C', oldText: 'A', request: { sequence: 1, stream: 'review' } }
  // The caller retains only its original request. Drop the reply before killing Chrome.
  const head = new TextEncoder().encode(JSON.stringify(edit))
  const saved = await store.compareExchangeHead({
    blocks: [],
    expected: null,
    expectedHead: null,
    head,
    id: 'request',
  })
  if (saved.status !== 'stored') throw new Error('request not durable')
  await next.fs.edit(edit)
}

async function replay(store: indexedDb.Store) {
  await using os = await Os.restore({ limits, permissions, programs: [fs()], store })
  await published(os)
  const saved = await store.load('request')
  if (!saved) throw new Error('lost request')
  const edit = JSON.parse(new TextDecoder().decode(saved.head))
  const denied = os.scope({ permissions: { read: [path] } })
  await refused(() => denied.fs.edit(edit), 'denied')
  const token = (await store.load('default'))?.token
  if ((await os.fs.readText({ path })).text !== 'C') throw new Error('lost commit')
  if ((await os.fs.edit(edit)).status !== 'committed') throw new Error('lost receipt')
  await refused(() => os.fs.edit({ ...edit, newText: 'D' }), 'mismatch')
  if ((await store.load('default'))?.token !== token) throw new Error('republished receipt')

  await using branch = await os.fork()
  await branch.fs.writeFile({ data: 'Z', mode: 'replace', path: first })
  const changes = await branch.diff()
  for (const data of ['Y', 'X']) await os.fs.writeFile({ data, mode: 'replace', path: first })
  const result = await os.apply({ changes, request: { sequence: 2, stream: 'apply' } })
  if (result.status !== 'conflict') throw new Error('accepted stale review after ABA')
  await published(os)

  const old = await os.fs.open({ path: second })
  await refused(() => denied.fs.rename({ path: first, to: second }), 'denied')
  await os.fs.rename({ path: first, to: second })
  if ((await old.read({ length: 1 }))[0] !== 66) throw new Error('lost displaced file')
  await using next = await Os.restore({ limits, permissions, programs: [fs()], store })
  await refused(() => old.dup(), 'ownership-lost')
  await refused(() => next.fs.open({ path: first }), 'not-found')
  if ((await next.fs.readText({ path: second })).text !== 'X') throw new Error('lost rename')
}

const navigation = performance.getEntriesByType('navigation')[0]
const reload = navigation instanceof PerformanceNavigationTiming && navigation.type === 'reload'
if (location.pathname === '/' && !reload) await barrier(true)
const store = await indexedDb({ key, name })
try {
  if (location.pathname === '/restart') {
    await replay(store)
    document.body.textContent = 'PASS restart: both files, edit receipt, denial, mismatch and ABA'
  } else if (location.pathname === '/reopen') {
    await commit(store)
    document.body.textContent = 'PASS reopen: one head, exact apply replay and unacknowledged edit'
  } else if (reload) {
    await restore(store)
    document.body.textContent = 'PASS reload: rollback, ownership, permissions and limits'
  } else {
    await abort(store)
    document.body.textContent = 'PASS seed: aborted two-file apply fenced the owner'
  }
} finally {
  store.close()
}
