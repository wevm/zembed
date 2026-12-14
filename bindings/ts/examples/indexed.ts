/** Save one reviewed document across a browser reload without saving guest authority. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'
import type { indexedDb } from 'zembed/stores'

const id = 'price'
const path = '/work/price.txt'
const encoder = new TextEncoder()

/**
 * Run first on a fresh database, then once after reload with the same host key.
 * @example
 * ```ts
 * import { indexedDb } from 'zembed/stores'
 * const store = await indexedDb({ name: 'review', key: crypto.getRandomValues(new Uint8Array(32)) })
 * try {
 *   await run({ store, reload: false })
 * } finally {
 *   store.close()
 * }
 * ```
 */
export async function run(options: run.Options) {
  const { store, reload } = options
  const key = await crypto.subtle.importKey(
    'raw',
    new Uint8Array(store.key),
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign', 'verify'],
  )
  // The host fixes one document and one policy. An external record cannot select another path.
  const label = encoder.encode(`review-v1\0${id}\0${path}\0`)
  const saved = await store.load(id)
  if (reload) {
    if (!saved || saved.head.length !== 64) throw new Error('missing review')
    const digest = saved.head.slice(0, 32)
    const signed = new Uint8Array([...label, ...digest])
    if (!(await crypto.subtle.verify('HMAC', key, saved.head.slice(32), signed)))
      throw new Error('invalid review')
    const data = await store.readBlock({ id, digest })
    await using next = await Os.create({
      files: { [path]: data },
      limits: { fuel: 25_000, memoryBytes: 3 << 20 },
      permissions: { read: [path] },
      programs: [fs()],
    })
    if ((await next.fs.readText({ path })).text !== 'X') throw new Error('wrong review')
    await using branch = await next.fork()
    await deny(() => branch.fs.appendFile({ data: 'Z', path }), 'denied')
    await deny(() => branch.scope({ limits: { fuel: 25_001 } }), 'limit')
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
  await branch.fs.writeFile({ data: 'X', mode: 'replace', path })
  const changes = await branch.diff()
  await branch.fs.writeFile({ data: 'Y', mode: 'replace', path })
  if ((await os.apply({ changes })).status !== 'committed') throw new Error('stale review')
  const data = new Uint8Array(await os.fs.readFile({ path }))
  const digest = new Uint8Array(await crypto.subtle.digest('SHA-256', data))
  const tag = await crypto.subtle.sign('HMAC', key, new Uint8Array([...label, ...digest]))
  const head = new Uint8Array([...digest, ...new Uint8Array(tag)])
  const result = await store.compareExchangeHead({
    blocks: [{ data, digest }],
    expected: null,
    expectedHead: null,
    head,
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

async function deny(action: () => unknown, code: string) {
  try {
    await action()
  } catch (error) {
    if (error instanceof Os.HostError && error.code === code) return
    throw error
  }
  throw new Error('unexpected grant')
}
