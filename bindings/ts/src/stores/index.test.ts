/** Claim private files across Wasm owners and real SQLite connections. @module */
import * as Fs from 'node:fs'
import * as Host from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { fs } from 'zembed/programs'
import { memory, sqlite } from 'zembed/stores'

describe('memory', () => {
  test('rejects token-only stores before reading or publishing', async () => {
    const { compareExchangeHead, ...rest } = memory()
    const legacy = { ...rest, compareExchange: compareExchangeHead }
    // @ts-expect-error A token-only adapter cannot fence a replacement with the same token.
    await expect(Os.restore({ store: legacy })).rejects.toMatchObject({ code: 'unsupported' })
    // @ts-expect-error Creation requires the same adapter as restoration.
    await expect(Os.create({ store: legacy })).rejects.toMatchObject({ code: 'unsupported' })
    expect(await legacy.load('default')).toBeNull()
  })

  test('claims only the selected machine and drains pending writes on close', async () => {
    const store = memory()
    await expect(Os.create({ id: 'work' })).rejects.toMatchObject({ code: 'unsupported' })
    await expect(Os.create({ id: '', store })).rejects.toMatchObject({ code: 'unsupported' })
    await using os = await Lite.create({ id: 'work', programs: [fs()], store })
    await expect(Os.restore({ store })).rejects.toMatchObject({ code: 'not-found' })
    await expect(Os.create({ id: 'work', store })).rejects.toMatchObject({ code: 'already-exists' })
    const data = new Uint8Array([255])
    const writes = Promise.all([
      os.fs.writeFile({ data, mode: 'create', path: 'log' }),
      os.scope({}).fs.appendFile({ data: 'A', path: 'log' }),
    ])
    data.fill(0)
    await os.close()
    await writes
    await expect(os.fs.readFile({ path: 'log' })).rejects.toMatchObject({ code: 'closed' })

    await using next = await Lite.restore({ id: 'work', programs: [fs()], store })
    expect(next.id).toBe('work')
    await expect(next.fs.open({ path: 'log' })).rejects.toMatchObject({ code: 'unsupported' })
    expect(await next.fs.readFile({ path: 'log' })).toStrictEqual(new Uint8Array([255, 65]))
    await using other = await Os.create({ store })
    expect(other.id).toBe('default')
    await expect(other.fs.readFile({ path: 'log' })).rejects.toMatchObject({ code: 'not-found' })
  })

  test('replays only the exact last edit with current permission', async () => {
    const store = memory()
    await using os = await Os.create({ files: { '/work/log': 'A' }, store })
    const { file } = await os.fs.readText({ path: 'log' })
    const edit = { file, newText: 'B', oldText: 'A', request: { sequence: 1, stream: 'a' } }
    const result = await os.fs.edit(edit)
    expect(result.status).toBe('committed')
    await expect(Os.restore({ permissions: {}, store })).rejects.toMatchObject({ code: 'denied' })
    await os.fs.appendFile({ data: 'C', path: 'log' })
    await using next = await Os.restore({ store })
    await expect(os.fs.readText({ path: 'log' })).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(os.fs.edit(edit)).rejects.toMatchObject({ code: 'ownership-lost' })
    const denied = next.scope({ permissions: { read: ['/work'] } })
    await expect(denied.fs.edit(edit)).rejects.toMatchObject({ code: 'denied' })
    expect(await next.fs.edit(edit)).toStrictEqual(result)
    await expect(next.fs.edit({ ...edit, newText: 'D' })).rejects.toMatchObject({
      code: 'mismatch',
    })
    await expect(
      next.fs.edit({ ...edit, request: { sequence: 3, stream: 'a' } }),
    ).rejects.toMatchObject({ code: 'gap' })
    const second = { ...edit, request: { sequence: 2, stream: 'a' } }
    expect(await next.fs.edit(second)).toStrictEqual({ status: 'conflict' })
    await using last = await Os.restore({ store })
    await expect(last.fs.edit(edit)).rejects.toMatchObject({ code: 'retired' })
    expect(await last.fs.edit(second)).toStrictEqual({ status: 'conflict' })
    expect((await last.fs.readText({ path: 'log' })).text).toBe('BC')
  })

  test('preserves the suffix across leaf splits, tail extension and a staged upload', async () => {
    const store = memory()
    const tail = '雪\n'.repeat(270_000)
    await using os = await Os.create({ files: { '/work/log': `A\n${tail}` }, store })
    for (let i = 0; i < 10; i++) {
      const { file } = await os.fs.readText({ lineCount: 1, path: 'log' })
      const result = await os.fs.edit({ file, newText: 'AX', oldText: 'A' })
      expect(result.status).toBe('committed')
      await os.fs.appendFile({ data: '!', path: 'log' })
    }
    await using next = await Os.restore({ store })
    const bytes = await next.fs.readFile({ path: 'log' })
    expect(new TextDecoder().decode(bytes)).toBe(`A${'X'.repeat(10)}\n${tail}${'!'.repeat(10)}`)
    expect((await next.fs.readText({ path: 'log', startLine: 270_002 })).text).toBe('!!!!!!!!!!')
  })
})

describe('sqlite', () => {
  test.each(['apply', 'write', 'restore'])(
    'rejects a reused token during %s',
    async (operation) => {
      using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
      const path = Path.join(dir.path, 'files.db')
      using db = new DatabaseSync(path)
      using peer = new DatabaseSync(path)
      const key = crypto.getRandomValues(new Uint8Array(32))
      const store = sqlite(db, { key })
      const other = sqlite(peer, { key })
      await using os = await Os.create({ files: { '/work/log': 'A' }, store })

      // Recreate after the owner reads its parent but before SQLite starts the transaction.
      const install = store.compareExchangeHead
      store.compareExchangeHead = async (proposal) => {
        peer.exec('DELETE FROM zembed_heads')
        await using replacement = await Os.create({ files: { '/work/log': 'B' }, store: other })
        expect(replacement.id).toBe(proposal.id)
        expect((await other.load(proposal.id))?.token).toBe(proposal.expected)
        return install(proposal)
      }
      async function stale() {
        if (operation === 'restore') return Os.restore({ store })
        if (operation === 'write') return os.fs.appendFile({ data: '!', path: 'log' })
        await using branch = await os.fork()
        await branch.fs.appendFile({ data: '!', path: 'log' })
        return os.apply({ changes: await branch.diff(), request: { sequence: 1, stream: 'apply' } })
      }
      await expect(stale()).rejects.toMatchObject({ code: 'ownership-lost' })

      await using next = await Os.restore({ store: other })
      expect((await next.fs.readText({ path: 'log' })).text).toBe('B')
    },
  )

  test('rolls back a failed publication and fences the private proposal', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    const path = Path.join(dir.path, 'files.db')
    using db = new DatabaseSync(path)
    const key = crypto.getRandomValues(new Uint8Array(32))
    const store = sqlite(db, { key })
    await using os = await Os.create({ store })
    await os.fs.writeText({ path: 'log', text: 'A' })
    db.exec(`CREATE TEMP TRIGGER stop AFTER UPDATE ON zembed_heads
             BEGIN SELECT RAISE(ABORT, 'refuse commit'); END`)
    await expect(os.fs.appendFile({ data: 'B', path: 'log' })).rejects.toMatchObject({
      code: 'uncertain',
    })
    await expect(os.fs.readFile({ path: 'log' })).rejects.toMatchObject({ code: 'ownership-lost' })
    using peer = new DatabaseSync(path)
    await using next = await Os.restore({ store: sqlite(peer, { key }) })
    expect((await next.fs.readText({ path: 'log' })).text).toBe('A')
  })

  test('checks even an unrelated file before replacing the previous owner', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await using os = await Os.create({ files: { '/work/a': 'A', '/work/b': 'B' }, store })
    expect((await os.fs.readText({ path: 'a' })).text).toBe('A')
    const before = await store.load('default')
    const wrong = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await expect(Os.restore({ store: wrong })).rejects.toMatchObject({ code: 'corrupt' })
    db.exec("UPDATE zembed_blocks SET data=x'43' WHERE data=x'42'")
    await expect(Os.restore({ store })).rejects.toMatchObject({ code: 'corrupt' })
    db.exec("DELETE FROM zembed_blocks WHERE data=x'43'")
    await expect(Os.restore({ store })).rejects.toMatchObject({ code: 'corrupt' })
    expect(await store.load('default')).toStrictEqual(before)
  })
})
