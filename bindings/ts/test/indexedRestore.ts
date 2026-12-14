/** Exercise stored Wasm owners through browser crashes and a refused head write. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'
import { indexedDb } from 'zembed/stores'

const name = 'private-files'
const key = Uint8Array.from({ length: 32 }, (_, i) => i + 1)
const path = '/work/log'
const permissions = { read: [path], write: [path] }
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

async function abort(store: indexedDb.Store) {
  await using os = await Os.create({
    files: { [path]: 'A' },
    limits,
    permissions,
    programs: [fs()],
    store,
  })
  const { file } = await os.fs.readText({ path })
  await refused(() => os.fs.edit({ file, newText: 'B', oldText: 'A' }), 'uncertain')
  await refused(() => os.fs.readText({ path }), 'ownership-lost')
  if ((await store.load('default'))?.token !== '1') throw new Error('published abort')
}

async function restore(store: indexedDb.Store) {
  const before = await store.load('default')
  if (before?.token !== '1') throw new Error('lost original head')
  await barrier(false)
  await refused(() => Os.restore({ limits, permissions: {}, programs: [fs()], store }), 'denied')
  if ((await store.load('default'))?.token !== '1') throw new Error('denial took ownership')
  await using os = await Os.restore({ limits, permissions, programs: [fs()], store })
  if ((await os.fs.readText({ path })).text !== 'A') throw new Error('published aborted bytes')
  await using next = await Os.restore({ limits, permissions, programs: [fs()], store })
  await refused(() => os.fs.readText({ path }), 'ownership-lost')
  await refused(() => next.scope({ limits: { fuel: 25_001 } }), 'limit')
}

async function commit(store: indexedDb.Store) {
  await using os = await Os.restore({ limits, permissions, programs: [fs()], store })
  const { file } = await os.fs.readText({ path })
  const edit = { file, newText: 'C', oldText: 'A', request: { sequence: 1, stream: 'review' } }
  // The caller retains only its original request. Drop the reply before killing Chrome.
  const head = new TextEncoder().encode(JSON.stringify(edit))
  const saved = await store.compareExchange({ blocks: [], expected: null, head, id: 'request' })
  if (saved.status !== 'stored') throw new Error('request not durable')
  await os.fs.edit(edit)
}

async function replay(store: indexedDb.Store) {
  await using os = await Os.restore({ limits, permissions, programs: [fs()], store })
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
}

const navigation = performance.getEntriesByType('navigation')[0]
const reload = navigation instanceof PerformanceNavigationTiming && navigation.type === 'reload'
if (location.pathname === '/' && !reload) await barrier(true)
const store = await indexedDb({ key, name })
try {
  if (location.pathname === '/restart') {
    await replay(store)
    document.body.textContent = 'PASS restart: edit receipt, denied replay and mismatch'
  } else if (location.pathname === '/reopen') {
    await commit(store)
    document.body.textContent = 'PASS reopen: stored edit without a retained reply'
  } else if (reload) {
    await restore(store)
    document.body.textContent = 'PASS reload: rollback, ownership, permissions and limits'
  } else {
    await abort(store)
    document.body.textContent = 'PASS seed: transaction abort fenced the owner'
  }
} finally {
  store.close()
}
