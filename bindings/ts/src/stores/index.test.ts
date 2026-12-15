/** Claim private files across Wasm owners and real SQLite connections. @module */
import * as Fs from 'node:fs'
import * as Host from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs } from 'zembed/tools'
import { memory, sqlite } from 'zembed/stores'

describe('memory', () => {
  test('claims only the selected machine and drains pending writes on close', async () => {
    const store = memory()
    await expect(Sandbox.create({ id: 'work' })).rejects.toMatchObject({ code: 'unsupported' })
    await expect(Sandbox.create({ id: '', store })).rejects.toMatchObject({ code: 'unsupported' })
    await using os = await Lite.create({ id: 'work', tools: [fs()], store })
    await expect(Sandbox.restore({ store })).rejects.toMatchObject({ code: 'not-found' })
    await expect(Sandbox.create({ id: 'work', store })).rejects.toMatchObject({
      code: 'already-exists',
    })
    const data = new Uint8Array([255])
    const writes = Promise.all([
      os.fs.writeFile('log', data, { mode: 'create' }),
      os.scope({}).fs.appendFile('log', 'A'),
    ])
    data.fill(0)
    await os.close()
    await writes
    await expect(os.fs.readFile('log')).rejects.toMatchObject({ code: 'closed' })

    await using next = await Lite.restore({ id: 'work', tools: [fs()], store })
    expect(next.id).toBe('work')
    expect(await next.fs.readFile('log')).toStrictEqual(new Uint8Array([255, 65]))
    await using other = await Sandbox.create({ store })
    expect(other.id).toBe('default')
    await expect(other.fs.readFile('log')).rejects.toMatchObject({ code: 'not-found' })
  })

  test('replays only the exact last edit with current permission', async () => {
    const store = memory()
    await using os = await Sandbox.create({ files: { '/work/log': 'A' }, store })
    const { file } = await os.fs.readText('log')
    const edit = { newText: 'B', oldText: 'A', request: { sequence: 1, stream: 'a' } }
    const result = await os.fs.edit(file, edit)
    expect(result.status).toBe('committed')
    await expect(
      Sandbox.restore({ permissions: { read: [], write: [] }, store }),
    ).rejects.toMatchObject({
      code: 'denied',
    })
    await os.fs.appendFile('log', 'C')
    await using next = await Sandbox.restore({ store })
    await expect(os.fs.readText('log')).rejects.toMatchObject({ code: 'ownership-lost' })
    await expect(os.fs.edit(file, edit)).rejects.toMatchObject({ code: 'ownership-lost' })
    const denied = next.scope({ permissions: { read: ['/work'] } })
    await expect(denied.fs.edit(file, edit)).rejects.toMatchObject({ code: 'denied' })
    expect(await next.fs.edit(file, edit)).toStrictEqual(result)
    await expect(next.fs.edit(file, { ...edit, newText: 'D' })).rejects.toMatchObject({
      code: 'mismatch',
    })
    await expect(
      next.fs.edit(file, { ...edit, request: { sequence: 3, stream: 'a' } }),
    ).rejects.toMatchObject({ code: 'gap' })
    const second = { ...edit, request: { sequence: 2, stream: 'a' } }
    expect(await next.fs.edit(file, second)).toStrictEqual({ status: 'conflict' })
    await using last = await Sandbox.restore({ store })
    await expect(last.fs.edit(file, edit)).rejects.toMatchObject({ code: 'retired' })
    expect(await last.fs.edit(file, second)).toStrictEqual({ status: 'conflict' })
    expect((await last.fs.readText('log')).text).toBe('BC')
  })

  test('preserves the suffix across leaf splits, tail extension and a staged upload', async () => {
    const store = memory()
    const tail = '雪\n'.repeat(270_000)
    await using os = await Sandbox.create({ files: { '/work/log': `A\n${tail}` }, store })
    for (let i = 0; i < 10; i++) {
      const { file } = await os.fs.readText('log', { lineCount: 1 })
      const result = await os.fs.edit(file, { newText: 'AX', oldText: 'A' })
      expect(result.status).toBe('committed')
      await os.fs.appendFile('log', '!')
    }
    await using next = await Sandbox.restore({ store })
    const bytes = await next.fs.readFile('log')
    expect(new TextDecoder().decode(bytes)).toBe(`A${'X'.repeat(10)}\n${tail}${'!'.repeat(10)}`)
    expect((await next.fs.readText('log', { startLine: 270_002 })).text).toBe('!!!!!!!!!!')
  })
})

describe('sqlite', () => {
  test('rolls back a failed publication and fences the private proposal', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    const path = Path.join(dir.path, 'files.db')
    using db = new DatabaseSync(path)
    const key = crypto.getRandomValues(new Uint8Array(32))
    const store = sqlite(db, { key })
    await using os = await Sandbox.create({ store })
    await os.fs.writeText('log', 'A')
    db.exec(`CREATE TEMP TRIGGER stop AFTER UPDATE ON zembed_heads
             BEGIN SELECT RAISE(ABORT, 'refuse commit'); END`)
    await expect(os.fs.appendFile('log', 'B')).rejects.toMatchObject({
      code: 'uncertain',
    })
    await expect(os.fs.readFile('log')).rejects.toMatchObject({ code: 'ownership-lost' })
    using peer = new DatabaseSync(path)
    await using next = await Sandbox.restore({ store: sqlite(peer, { key }) })
    expect((await next.fs.readText('log')).text).toBe('A')
  })

  test('checks even an unrelated file before replacing the previous owner', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await using os = await Sandbox.create({ files: { '/work/a': 'A', '/work/b': 'B' }, store })
    expect((await os.fs.readText('a')).text).toBe('A')
    const before = await store.load('default')
    const wrong = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await expect(Sandbox.restore({ store: wrong })).rejects.toMatchObject({ code: 'corrupt' })
    db.exec("UPDATE zembed_blocks SET data=x'43' WHERE data=x'42'")
    await expect(Sandbox.restore({ store })).rejects.toMatchObject({ code: 'corrupt' })
    db.exec("DELETE FROM zembed_blocks WHERE data=x'43'")
    await expect(Sandbox.restore({ store })).rejects.toMatchObject({ code: 'corrupt' })
    expect(await store.load('default')).toStrictEqual(before)
  })
})
