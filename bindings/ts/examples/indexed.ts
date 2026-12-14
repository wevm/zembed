/** Save one reviewed document across a browser reload without saving guest authority. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'
import type { indexedDb } from 'zembed/stores'

const encoder = new TextEncoder()
const id = 'price'
const path = '/work/price.txt'

/**
 * Run first on a fresh database, then once after reload with the same host key.
 * @example
 * ```ts
 * import { indexedDb } from 'zembed/stores'
 *
 * const store = await indexedDb({ key: crypto.getRandomValues(new Uint8Array(32)), name: 'review' })
 *
 * try {
 *   await run({ reload: false, store })
 * } finally {
 *   store.close()
 * }
 * ```
 */
export async function run(options: run.Options) {
  const { reload, store } = options
  const key = await crypto.subtle.importKey(
    'raw',
    new Uint8Array(store.key),
    { hash: 'SHA-256', name: 'HMAC' },
    false,
    ['sign', 'verify'],
  )

  // Bind the review to the document and path the host chose.
  const label = encoder.encode(`review-v1\0${id}\0${path}\0`)
  const saved = await store.load(id)

  if (reload) {
    if (!saved || saved.head.length !== 64) throw new Error('missing review')

    const digest = saved.head.slice(0, 32)
    const signed = new Uint8Array([...label, ...digest])
    if (!(await crypto.subtle.verify('HMAC', key, saved.head.slice(32), signed)))
      throw new Error('invalid review')

    await using reader = await Os.create({
      files: { [path]: await store.readBlock({ digest, id }) },
      limits: { fuel: 25_000, memoryBytes: 3 << 20 },
      permissions: { read: [path] },
      programs: [fs()],
    })

    if ((await reader.fs.readText({ path })).text !== 'X') throw new Error('wrong review')

    await using branch = await reader.fork()
    await expectDenial(() => branch.fs.appendFile({ data: 'Z', path }), 'denied')
    await expectDenial(() => branch.scope({ limits: { fuel: 25_001 } }), 'limit')

    return
  }

  if (saved) throw new Error('existing review')

  await using os = await Os.create({
    files: { [path]: 'A' },
    limits: { fuel: 25_000, memoryBytes: 3 << 20 },
    permissions: { read: [path], write: [path] },
    programs: [fs()],
  })
  await using branch = await os.fork()

  // The review covers X, even if the branch changes to Y before the commit.
  await branch.fs.writeFile({ data: 'X', mode: 'replace', path })
  const changes = await branch.diff()
  await branch.fs.writeFile({ data: 'Y', mode: 'replace', path })

  if ((await os.apply({ changes })).status !== 'committed') throw new Error('stale review')

  const data = new Uint8Array(await os.fs.readFile({ path }))
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', data))
  const tag = await crypto.subtle.sign('HMAC', key, new Uint8Array([...label, ...digest]))

  const result = await store.compareExchangeHead({
    blocks: [{ data, digest }],
    expected: null,
    expectedHead: null,
    head: new Uint8Array([...digest, ...new Uint8Array(tag)]),
    id,
  })
  if (result.status !== 'stored') throw new Error(result.status)
}

/** Inputs for one browser page. */
export declare namespace run {
  /** The host supplies the phase and a dedicated tenant store. */
  type Options = {
    /** Read the committed document on the second page. */
    reload: boolean
    /** Keep this connection outside guest code. */
    store: indexedDb.Store
  }
}

async function expectDenial(action: () => unknown, code: string) {
  try {
    await action()
  } catch (error) {
    if (error instanceof Os.HostError && error.code === code) return
    throw error
  }

  throw new Error('unexpected grant')
}
