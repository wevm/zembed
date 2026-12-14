/** Claim private files across Wasm owners and real SQLite connections. @module */
import * as Fs from 'node:fs'
import * as Host from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'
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
    expect(next.capabilities).toStrictEqual({
      hostTools: [],
      languages: [],
      net: { hosts: [], methods: [] },
    })
    const log = await next.fs.open({ path: 'log' })
    expect(await log.read({ length: 2 })).toStrictEqual(new Uint8Array([255, 65]))
    await log.close()
    expect(await next.fs.readFile({ path: 'log' })).toStrictEqual(new Uint8Array([255, 65]))
    await using other = await Os.create({ store })
    expect(other.id).toBe('default')
    await expect(other.fs.readFile({ path: 'log' })).rejects.toMatchObject({ code: 'not-found' })
  })

  test('scopes scans and publishes a patch and append in order without shell access', async () => {
    const store = memory()
    await expect(Lite.create({ programs: [fs(), sh()], store })).rejects.toMatchObject({
      code: 'unsupported',
    })
    const path = '/work/src/a'
    await using os = await Os.create({ files: { [path]: 'one\n', '/work/b': 'two' }, store })
    const reader = os.scope({ permissions: { read: ['/work/src'] } }).fs
    const denied = new Os.HostError('denied')
    await expect(reader.glob({ path: '/work', pattern: '*' })).rejects.toThrow(denied)
    await expect(reader.grep({ path: '/work', text: 'two' })).rejects.toThrow(denied)
    await expect(reader.appendFile({ data: '!', path })).rejects.toThrow(denied)
    const { file } = await reader.readText({ path })
    const change = {
      ifVersion: file.version,
      patch: '--- a/a\n+++ b/a\n@@ -1,1 +1,1 @@\n-one\n+猫\n',
      path: 'src',
    }
    await expect(reader.applyPatch(change)).rejects.toThrow(denied)
    expect(await os.fs.applyPatch({ ...change, patch: 'bad' })).toStrictEqual({
      status: 'invalid-patch',
    })
    const patch = await os.fs.applyPatch(change)
    expect(patch).toStrictEqual({
      paths: [path],
      status: 'committed',
      version: (await reader.readText({ path })).file.version,
    })
    expect(await os.fs.applyPatch(change)).toStrictEqual({ status: 'conflict' })
    const scan = { path: 'src', text: 'two' }
    const [, result] = await Promise.all([
      os.fs.appendFile({ data: 'two two', path }),
      reader.grep({ ...scan, maxResults: 1 }),
    ])
    expect(result).toStrictEqual({
      matches: [{ endByte: 7, line: 2, path, startByte: 4 }],
      truncated: true,
    })
    await using next = await Os.restore({ store })
    expect(await next.fs.glob({ path: 'src', pattern: '*' })).toStrictEqual({
      paths: [path],
      truncated: false,
    })
    expect((await next.fs.readText({ path })).text).toBe('猫\ntwo two')
    await expect(reader.grep(scan)).rejects.toMatchObject({ code: 'ownership-lost' })
  })

  test('captures shared paths and records a stale edit after rename', async () => {
    const store = memory()
    await using os = await Os.create({ files: { '/work/a': 'A', '/work/b': 'B' }, store })
    const { file } = await os.fs.readText({ path: 'a' })
    const paths = new Uint8Array(new SharedArrayBuffer(2))
    paths.set([97, 99])
    const pending = os.fs.rename({ path: paths.subarray(0, 1), to: paths.subarray(1) })
    paths.fill(98)
    await pending
    const request = { sequence: 1, stream: 'removed' }
    const edit = { file, newText: 'X', oldText: 'A', request }
    expect(await os.fs.edit(edit)).toStrictEqual({ status: 'conflict' })
    await using next = await Os.restore({ store })
    expect((await next.fs.readText({ path: 'c' })).text).toBe('A')
    expect((await next.fs.readText({ path: 'b' })).text).toBe('B')
    expect(await next.fs.edit(edit)).toStrictEqual({ status: 'conflict' })
  })

  test('shares cursors across rename and unlink but fences every handle on takeover', async () => {
    const store = memory()
    await using os = await Os.create({ files: { '/work/a': 'abc' }, store })
    const reader = os.scope({ permissions: { read: ['/work/a'] } }).fs
    const denied = new Os.HostError('denied')
    const move = { path: 'a', to: 'b' }
    await expect(reader.rename(move)).rejects.toThrow(denied)
    await expect(reader.rm({ path: 'a' })).rejects.toThrow(denied)
    const file = await reader.open({ path: 'a' })
    const dup = await file.dup()
    await os.fs.rename(move)
    await expect(reader.open({ path: 'b' })).rejects.toThrow(denied)
    expect(await file.read({ length: 1 })).toStrictEqual(new Uint8Array([97]))
    await os.fs.rm({ path: 'b' })
    await os.fs.appendFile({ data: 'new', path: 'a' })
    const bytes = new Uint8Array(5).fill(42)
    const buffer = bytes.subarray(1, 4)
    const input = { buffer, offset: 2n }
    const pending = dup.readInto(input)
    input.buffer = new Uint8Array(1)
    input.offset = 0n
    expect(await pending).toBe(1)
    expect([...bytes]).toStrictEqual([42, 99, 42, 42, 42])
    const invalid = dup.readInto(input)
    input.buffer.buffer.transfer()
    await expect(invalid).rejects.toThrow(new Os.HostError('invalid-range'))
    expect(await file.readInto({ buffer })).toBe(2)
    expect([...bytes]).toStrictEqual([42, 98, 99, 42, 42])
    await using next = await Os.restore({ store })
    expect((await next.fs.readText({ path: 'a' })).text).toBe('new')
    await expect(next.fs.open({ path: 'b' })).rejects.toMatchObject({ code: 'not-found' })
    const lost = new Os.HostError('ownership-lost')
    await expect(file.read({ length: 1 })).rejects.toThrow(lost)
    await expect(dup.readInto({ buffer, offset: 0n })).rejects.toThrow(lost)
    expect([...bytes]).toStrictEqual([42, 98, 99, 42, 42])
    await expect(dup.dup()).rejects.toThrow(lost)
    await expect(dup.close()).rejects.toThrow(lost)
    await expect(file.close()).rejects.toThrow(lost)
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
