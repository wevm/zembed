/** Claim private files across Wasm owners and real SQLite connections. @module */
import * as Fs from 'node:fs'
import * as Host from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs, javascript, python, sh, tool } from 'zembed/tools'
import { memory, sqlite } from 'zembed/stores'

// The two latest heads witness a retry. Any other stale token reports an uncertain outcome.
async function exchanges(store: Sandbox.Store) {
  const head = (byte: number) => Uint8Array.of(byte)
  const publish = (expected: string | null, byte: number) =>
    store.compareExchange({ blocks: [], expected, head: head(byte), id: 'a' })
  expect(await store.load('a')).toBe(null)
  expect(await publish(null, 1)).toStrictEqual({ status: 'stored', token: '1' })
  expect(await publish('1', 2)).toStrictEqual({ status: 'stored', token: '2' })
  expect(await publish('1', 2)).toStrictEqual({ status: 'replayed' })
  expect(await publish('1', 9)).toStrictEqual({ status: 'conflict' })
  expect(await publish(null, 1)).toStrictEqual({ status: 'replayed' })
  expect(await publish(null, 9)).toStrictEqual({ status: 'conflict' })
  expect(await publish('7', 2)).toStrictEqual({ status: 'uncertain' })
  expect(await store.load('a')).toStrictEqual({ head: head(2), token: '2' })
  const digest = new Uint8Array(32).fill(7)
  const block = (byte: number) => ({ blocks: [{ data: head(byte), digest }], id: 'a' })
  await store.writeBlocks(block(1))
  await store.writeBlocks(block(1))
  await expect(store.writeBlocks(block(2))).rejects.toThrow(new Sandbox.HostError('corrupt'))
  expect(await store.readBlock({ digest, id: 'a' })).toStrictEqual(head(1))
  await expect(store.readBlock({ digest, id: 'b' })).rejects.toThrow(
    new Sandbox.HostError('corrupt'),
  )
}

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

  test('keeps shell and Python edits past a lost owner and resumes a shell wait once', async () => {
    const store = memory()
    const tools = [javascript(), sh(), python(), fs()]
    await using os = await Sandbox.create({ store, tools })
    await os.sh.exec('printf 120 >> n')
    await os.py.exec("v = int(open('n').read())\nopen('n', 'w').write(str(v + 8))")
    using order = os.sh.spawn('printf A >> log; hand build; cat n log', { id: 'turn-1' })
    const wait = await order.next()
    const checkpoint = await order.checkpoint()

    // The owner dies at the pending action without closing.
    await using next = await Sandbox.restore({ store, tools })
    const read = await next.js.exec("text(await tools.fs.readFile('n', 'utf8'))")
    expect(read.output).toStrictEqual([{ text: '128', type: 'text' }])
    await expect(os.sh.exec('printf 9 >> n')).rejects.toMatchObject({ code: 'ownership-lost' })
    using resumed = next.sh.restore({ checkpoint })
    const first = wait?.pending[0]
    const again = (await resumed.next())?.pending[0]
    if (first?.type !== 'tool' || again?.type !== 'tool') throw new Error('Expected commands.')
    expect(again.operationId).toBe(first.operationId)
    resumed.resolve({ id: again.id, value: { status: 0, stdout: 'built\n' } })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result?.value).toStrictEqual({
      exitCode: 0,
      stderr: '',
      stdout: 'built\n128A',
    })
  })

  test('publishes from the expected token and witnesses only the last two heads', async () => {
    await exchanges(memory())
  })

  test('caps the number of sandboxes in one store', async () => {
    const store = memory()
    for (let i = 0; i < 1024; i++) await store.writeBlocks({ blocks: [], id: String(i) })
    await store.writeBlocks({ blocks: [], id: '0' })
    await expect(store.writeBlocks({ blocks: [], id: '1024' })).rejects.toThrow(
      new Sandbox.HostError('limit'),
    )
  })

  test('reports a failing or malformed store without trusting its replies', async () => {
    const base = memory()
    const store = (patch: Partial<Sandbox.Store>): Sandbox.Store => ({ ...base, ...patch })
    const fail = async () => {
      throw new Error('secret')
    }
    const code = (value: Sandbox.HostError['code']) => new Sandbox.HostError(value)
    await expect(Sandbox.create({ store: store({ key: new Uint8Array(16) }) })).rejects.toThrow(
      code('unsupported'),
    )
    await expect(Sandbox.create({ id: 'x'.repeat(256), store: base })).rejects.toThrow(
      code('unsupported'),
    )
    await expect(Sandbox.create({ store: store({ load: fail }) })).rejects.toThrow(code('storage'))
    const head = { head: 'x' as unknown as Uint8Array, token: '1' }
    await expect(Sandbox.restore({ store: store({ load: async () => head }) })).rejects.toThrow(
      code('corrupt'),
    )
    for (const reply of [{ status: 'uncertain' }, { status: 'stored', token: '' }])
      await expect(
        Sandbox.create({ store: store({ compareExchange: async () => reply as never }) }),
      ).rejects.toThrow(code('uncertain'))
    await expect(Sandbox.create({ store: store({ compareExchange: fail }) })).rejects.toThrow(
      code('uncertain'),
    )
    // A lost race reports an existing sandbox at creation and lost ownership afterwards.
    const lost = async () => ({ status: 'replayed' }) as const
    await expect(Sandbox.create({ store: store({ compareExchange: lost }) })).rejects.toThrow(
      code('already-exists'),
    )
    let published = 0
    const racing = store({
      compareExchange: (options) => (published++ ? lost() : base.compareExchange(options)),
    })
    await using raced = await Sandbox.create({ id: 'raced', store: racing })
    await expect(raced.fs.writeText('a', 'A')).rejects.toThrow(code('ownership-lost'))
    await using os = await Sandbox.create({ files: { '/work/a': 'A' }, store: base })
    await os.close()
    await expect(Sandbox.restore({ store: store({ readBlock: fail }) })).rejects.toThrow(
      code('storage'),
    )
    await expect(
      Sandbox.restore({ store: store({ readBlock: async () => 'A' as never }) }),
    ).rejects.toThrow(code('corrupt'))
    await using next = await Sandbox.restore({ store: base })
    expect(await next.fs.readFile('a', 'utf8')).toBe('A')
  })
})

describe('sqlite', () => {
  test('validates the key and connection before creating tables', () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    using volatile = new DatabaseSync(':memory:')
    const key = crypto.getRandomValues(new Uint8Array(32))
    expect(() => sqlite(db, { key: new Uint8Array(31) })).toThrow(
      new Sandbox.HostError('unsupported'),
    )
    expect(() => sqlite(db, { key: [...key] as never })).toThrow(
      new Sandbox.HostError('unsupported'),
    )
    // An in-memory database cannot use WAL, so it never passes for durable storage.
    expect(() => sqlite(volatile, { key })).toThrow(new Sandbox.HostError('storage'))
    db.exec('BEGIN')
    expect(() => sqlite(db, { key })).toThrow(new Sandbox.HostError('storage'))
    db.exec('ROLLBACK')
    const tables = "SELECT count(*) AS n FROM sqlite_master WHERE type='table'"
    expect(db.prepare(tables).get()?.n).toBe(0)
    sqlite(db, { key })
    expect(db.prepare(tables).get()?.n).toBe(2)
  })

  test('publishes from the expected token and refuses a corrupt head row', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await exchanges(store)
    // The id 'b' is stored as its UTF-8 bytes, and tokens start at one.
    db.exec("INSERT INTO zembed_heads VALUES(x'62', 0, x'00', NULL)")
    await expect(store.load('b')).rejects.toThrow(new Sandbox.HostError('corrupt'))
  })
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

  test('stops a manual cell before a refused write exposes work or a snapshot', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    const sent: string[] = []
    const os = await Sandbox.create({
      files: { '/work/log': 'A' },
      store,
      tools: [
        javascript({ lib: ['node'] }),
        tool({ name: 'build', actions: { start: () => sent.push('build') } }),
      ],
    })
    db.exec(`CREATE TEMP TRIGGER stop BEFORE UPDATE ON zembed_heads
             BEGIN SELECT RAISE(ABORT, 'refuse commit'); END`)
    const cell = os.js.spawn(`require('fs').appendFileSync('log', 'B')
      await tools.build.start(); await tools.review()`)
    try {
      expect(() => cell.state).toThrow(expect.objectContaining({ code: 'busy' }))
      expect(() => cell.snapshot()).toThrow(expect.objectContaining({ code: 'busy' }))
      await expect(cell.next()).rejects.toMatchObject({ code: 'uncertain' })
      await expect(cell.next()).rejects.toMatchObject({ code: 'ownership-lost' })
      expect(() => cell.state).toThrow(expect.objectContaining({ code: 'ownership-lost' }))
      expect(() => cell.snapshot()).toThrow(expect.objectContaining({ code: 'ownership-lost' }))
      expect(sent).toStrictEqual([])
    } finally {
      cell.close()
      await os.close()
    }
    db.exec('DROP TRIGGER stop')
    await using next = await Sandbox.restore({ store })
    expect(await next.fs.readFile('log', 'utf8')).toBe('A')
  })

  test('holds a synchronous reply report until its write commits', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await using box = await Sandbox.create({ store, tools: [javascript({ lib: ['node'] })] })
    for (const refuse of [false, true]) {
      using cell = box.js.spawn(`await tools.approve()
        require('fs').appendFileSync('log', 'P'); return 'published'`)
      const id = (await cell.next())!.pending[0]!.id
      if (refuse)
        db.exec(`CREATE TEMP TRIGGER stop BEFORE UPDATE ON zembed_heads
                 BEGIN SELECT RAISE(ABORT, 'refuse commit'); END`)
      const report = cell.resolve({ id, value: true })
      expect(() => report.status).toThrow(expect.objectContaining({ code: 'busy' }))
      if (refuse) {
        await expect(cell.next()).rejects.toMatchObject({ code: 'uncertain' })
        expect(() => report.value).toThrow(expect.objectContaining({ code: 'ownership-lost' }))
      } else {
        expect(await cell.next()).toBeUndefined()
        expect(report.value).toBe('published')
        expect(await box.fs.readFile('log', 'utf8')).toBe('P')
      }
    }
  })

  test('never returns a terminal success if the last file commit fails', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await using box = await Sandbox.create({ store })
    using cell = box.js.spawn(`await tools.fs.appendFile('log', 'P'); return 'published'`)
    db.exec(`CREATE TEMP TRIGGER stop BEFORE UPDATE ON zembed_heads
             BEGIN SELECT RAISE(ABORT, 'refuse commit'); END`)
    await expect(cell.next()).rejects.toMatchObject({ code: 'uncertain' })
    expect(cell.result).toBeUndefined()
    await expect(cell.next()).rejects.toMatchObject({ code: 'ownership-lost' })
    cell.close()
    expect(cell.result).toBeUndefined()
  })

  test('reports a refused deferred write on close even without a next step', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-store-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    const box = await Sandbox.create({ store, tools: [javascript({ lib: ['node'] })] })
    db.exec(`CREATE TEMP TRIGGER stop BEFORE UPDATE ON zembed_heads
             BEGIN SELECT RAISE(ABORT, 'refuse commit'); END`)
    const cell = box.js.spawn(`require('fs').appendFileSync('log', 'lost'); return 'published'`)
    cell.close()
    await expect(box.close()).rejects.toMatchObject({ code: 'uncertain' })
    expect(() => cell.state).toThrow(expect.objectContaining({ code: 'closed' }))
    expect(cell.result).toBeUndefined()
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
