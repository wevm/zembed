/** Exercise real browser transactions across connections and a page reload. @module */
import { indexedDb } from 'zembed/stores'
import { run } from '../examples/indexed.js'

const id = 'machine'
const key = Uint8Array.from({ length: 32 }, (_, index) => index)
const name = 'store-test'
const data = new TextEncoder().encode('abc')
const digest = Uint8Array.fromHex(
  'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
)
const blocks = [{ data, digest }]
const proposal = { blocks, expected: null, expectedHead: null, head: Uint8Array.of(1), id }
const second = {
  blocks: [],
  expected: '1',
  expectedHead: proposal.head,
  head: Uint8Array.of(2),
  id,
}
const third = { ...proposal, expected: '2', expectedHead: second.head }

function equal(actual: unknown, expected: unknown) {
  if (JSON.stringify(actual) !== JSON.stringify(expected))
    throw new Error(`Expected ${JSON.stringify(expected)}, received ${JSON.stringify(actual)}`)
}

async function rejects(work: Promise<unknown>, message: string) {
  try {
    await work
  } catch (error) {
    if (error instanceof Error && error.message === message) return
    throw error
  }
  throw new Error(`Expected ${message}`)
}

async function race(store: indexedDb.Store) {
  const other = await indexedDb({ key, name })
  try {
    for (const same of [false, true]) {
      const id = `race-${same}`
      const head = Uint8Array.of(same ? 1 : 2)
      const [a, b] = await Promise.all([
        store.compareExchangeHead({ ...proposal, id }),
        other.compareExchangeHead({ ...proposal, head, id }),
      ])
      const first = a.status === 'stored'
      equal(first ? a : b, { status: 'stored', token: '1' })
      equal(first ? b : a, { status: same ? 'replayed' : 'conflict' })
      equal(await other.load(id), { head: first ? proposal.head : head, token: '1' })
    }
  } finally {
    other.close()
  }
}

// Force a late constraint error after the adapter queues its last request.
async function abort() {
  const name = 'abort-test'
  await new Promise<void>((resolve, reject) => {
    const request = indexedDB.open(name, 1)
    request.onupgradeneeded = () => {
      const heads = request.result.createObjectStore('heads')
      heads.createIndex('only-one', 'token', { unique: true })
      request.result.createObjectStore('blocks')
    }
    request.onsuccess = () => {
      request.result.close()
      resolve()
    }
    request.onerror = () => reject(request.error)
  })
  const store = await indexedDb({ key, name })
  try {
    equal(await store.compareExchangeHead(proposal), { status: 'stored', token: '1' })
    const result = await store
      .compareExchangeHead({ ...proposal, id: 'other' })
      .catch((error: unknown) => {
        if (error instanceof DOMException) return error.name
        throw error
      })
    equal(result, 'ConstraintError')
    equal(await store.load('other'), null)
  } finally {
    store.close()
  }
}

async function damage(store: indexedDb.Store) {
  const db = await new Promise<IDBDatabase>((resolve, reject) => {
    const request = indexedDB.open(name)
    request.onsuccess = () => resolve(request.result)
    request.onerror = () => reject(request.error)
  })
  try {
    // Queue a valid replacement between the adapter's read and its write transaction.
    const replace = 'replacement'
    await store.compareExchangeHead({ ...proposal, id: replace })
    const pending = store.compareExchangeHead({ ...second, id: replace })
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction(['blocks', 'heads'], 'readwrite')
      tx.objectStore('blocks').put(Uint8Array.of(9), [id, digest.toHex()])
      const heads = tx.objectStore('heads')
      heads.put({ head: data, token: '1', witnesses: [digest.toHex()] }, replace)
      const witnesses = [digest.toHex(), digest.toHex()]
      const last = { head: data, token: '18446744073709551615', witnesses }
      heads.put(last, 'last')
      heads.put({ ...last, token: '18446744073709551616' }, 'overflow')
      heads.put({ ...last, witnesses: witnesses.slice(0, 1) }, 'short')
      heads.put({ ...last, witnesses: [digest.toHex(), 'x'] }, 'bad-prior')
      const request = heads.get('race-true')
      request.onsuccess = () =>
        heads.put({ ...request.result, head: Uint8Array.of(9) }, 'race-true')
      tx.oncomplete = () => resolve()
      tx.onabort = () => reject(tx.error)
    })
    equal(await pending, { status: 'conflict' })
    equal(await store.load(replace), { head: data, token: '1' })
  } finally {
    db.close()
  }
}

async function recover(store: indexedDb.Store) {
  equal(await store.load(id), { head: proposal.head, token: '1' })
  equal(await store.readBlock({ digest, id }), data)
  await store.writeBlocks({ blocks, id })
  equal(await store.compareExchangeHead({ ...second, expectedHead: Uint8Array.of(9) }), {
    status: 'conflict',
  })
  equal(await store.load(id), { head: proposal.head, token: '1' })
  equal(await store.compareExchangeHead(second), { status: 'stored', token: '2' })
  equal(await store.compareExchangeHead(proposal), { status: 'replayed' })
  equal(await store.compareExchangeHead({ ...proposal, head: second.head }), { status: 'conflict' })
  equal(await store.compareExchangeHead(third), {
    status: 'stored',
    token: '3',
  })
  equal(await store.compareExchangeHead(proposal), { status: 'uncertain' })
  equal(await store.compareExchangeHead(second), { status: 'replayed' })

  await rejects(store.readBlock({ digest, id: 'other' }), 'missing-block')
  await rejects(
    store.writeBlocks({ blocks: [{ data: Uint8Array.of(0), digest }], id }),
    'corrupt-block',
  )
  await damage(store)
  const expected = '18446744073709551615'
  await rejects(
    store.compareExchangeHead({ ...proposal, expected, expectedHead: data, id: 'last' }),
    'token-exhausted',
  )
  equal(await store.load('last'), { head: data, token: expected })
  for (const invalid of ['overflow', 'short', 'bad-prior'])
    await rejects(store.load(invalid), 'corrupt-head')
  await rejects(store.load('race-true'), 'corrupt-head')
  await rejects(store.compareExchangeHead({ ...second, id: 'race-true' }), 'corrupt-head')
  await rejects(store.readBlock({ digest, id }), 'corrupt-block')
  await rejects(store.writeBlocks({ blocks, id }), 'corrupt-block')
  // A block collision must leave both witnesses intact.
  await rejects(
    store.compareExchangeHead({ ...proposal, expected: '3', expectedHead: third.head }),
    'corrupt-block',
  )
  equal(await store.load(id), { head: proposal.head, token: '3' })
  equal(await store.compareExchangeHead(second), { status: 'replayed' })
  await rejects(store.readBlock({ digest, id }), 'corrupt-block')
}

const store = await indexedDb({ key, name })
try {
  equal(store.key === key, false)
  equal(store.key, key)
  const navigation = performance.getEntriesByType('navigation')[0]
  const reopen = location.pathname === '/reopen'
  const restart = location.pathname === '/restart'
  const reload =
    restart ||
    reopen ||
    (navigation instanceof PerformanceNavigationTiming && navigation.type === 'reload')
  await run({ reload, store })
  if (restart) {
    equal(await store.load('latest'), { head: proposal.head, token: '1' })
    equal(await store.readBlock({ digest, id: 'latest' }), data)
    equal(await store.load(id), { head: proposal.head, token: '3' })
    equal(await store.compareExchangeHead(third), { status: 'replayed' })
    const aborted = await indexedDb({ key, name: 'abort-test' })
    try {
      equal(await aborted.load('other'), null)
      await rejects(aborted.readBlock({ digest, id: 'other' }), 'missing-block')
    } finally {
      aborted.close()
    }
    document.body.textContent = 'PASS restart: committed bytes, prior witness and aborted batch'
  } else if (reopen) {
    equal(await store.compareExchangeHead({ ...proposal, id: 'latest' }), {
      status: 'stored',
      token: '1',
    })
    document.body.textContent = 'PASS reopen: authenticated review in a fresh Chrome target'
  } else if (reload) {
    await recover(store)
    document.body.textContent =
      'PASS reload: lost result, witness eviction, head and block tampering, abort'
  } else {
    equal(await store.load(id), null)
    await rejects(indexedDb({ key, name: '' }), 'invalid-name')
    await rejects(indexedDb({ key: new Uint8Array(31), name }), 'invalid-bytes')
    await rejects(store.load(''), 'invalid-id')
    equal(await store.load('雪'.repeat(85)), null)
    await rejects(store.load('雪'.repeat(85) + 'x'), 'invalid-id')
    await rejects(store.load('a\0b'), 'invalid-id')
    await rejects(
      store.compareExchangeHead({ ...proposal, head: new Uint8Array(4097) }),
      'head-limit',
    )
    await rejects(store.writeBlocks({ blocks: Array(257).fill(blocks[0]), id }), 'batch-limit')
    await rejects(
      store.writeBlocks({ blocks: [{ data: new Uint8Array((5 << 20) + 1), digest }], id }),
      'block-limit',
    )
    await rejects(store.readBlock({ digest, id: '' }), 'invalid-id')
    await rejects(store.writeBlocks({ blocks, id: '' }), 'invalid-id')
    await rejects(store.compareExchangeHead({ ...second, expected: '0' }), 'bad-token')
    await race(store)
    await abort()
    // Discard the outcome and recover from only the original proposal after reload.
    await store.compareExchangeHead(proposal)
    document.body.textContent = `PASS seed: equal and different CAS races, ${navigator.userAgent}`
  }
} finally {
  store.close()
}
