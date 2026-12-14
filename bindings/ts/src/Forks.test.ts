/** Review and publish private files through independent Wasm volumes. @module */
import * as Fs from 'node:fs'
import * as Host from 'node:os'
import * as Path from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { Os } from 'zembed/lite'
import { fs, javascript } from 'zembed/programs'
import { memory, sqlite } from 'zembed/stores'

const closed = new Os.HostError('closed')
const denied = new Os.HostError('denied')
const encoder = new TextEncoder()
const lost = new Os.HostError('ownership-lost')

describe('fork', () => {
  test('retains each job ceiling without granting commands', async () => {
    const limits = { ioBytes: 128, outputBytes: 64, pipeBytes: 32 }
    await using os = await Os.create({ limits, programs: [fs()] })
    await using branch = await os.fork()
    const view = branch.scope({})
    view.scope({ limits })
    expect('command' in view).toBe(false)
    for (const [field, value] of Object.entries(limits)) {
      expect(() => view.scope({ limits: { [field]: value + 1 } })).toThrow(
        new Os.HostError('limit'),
      )
    }
  })

  test('inherits private grants and cwd without inheriting host tools', async () => {
    const read = ['/work/src']
    await using os = await Os.create({
      cwd: '/work/src',
      files: { '/work/src/a': 'A', '/work/other': 'B' },
      permissions: { read, write: ['/work/src'] },
      programs: [fs(), javascript({ tools: { price: () => 42 } })],
    })
    read[0] = '/work'
    await using branch = await os.fork()
    expect(branch.capabilities).toStrictEqual({
      hostTools: [],
      languages: [],
      net: { hosts: [], methods: [] },
    })
    expect('js' in branch).toBe(false)
    expect(() => branch.scope({ tools: ['price'] })).toThrow(denied)
    expect(() => branch.scope({ permissions: { read: ['/work'] } })).toThrow(denied)
    await expect(branch.fs.readFile({ path: '/work/other' })).rejects.toThrow(denied)
    await expect(branch.fs.appendFile({ path: '/work/other', data: 'X' })).rejects.toThrow(denied)

    const view = branch.scope({ permissions: { read: ['/work/src/a'] } })
    expect((await view.fs.readText({ path: 'a' })).text).toBe('A')
    await expect(view.fs.appendFile({ path: 'a', data: 'X' })).rejects.toThrow(denied)
    const allowed = branch.scope({ permissions: { write: ['/work/src/a'] } })
    await allowed.fs.appendFile({ path: 'a', data: 'X' })
    expect(await os.apply({ changes: await branch.diff() })).toStrictEqual({ status: 'committed' })
    expect((await os.fs.readText({ path: 'a' })).text).toBe('AX')
  })

  test('keeps owner operations off scopes and closes all branch views together', async () => {
    await using os = await Os.create({ programs: [fs()] })
    await using branch = await os.fork()
    const view = branch.scope({})
    for (const target of [os.scope({}), branch, view]) {
      expect('apply' in target).toBe(false)
      expect('fork' in target).toBe(false)
    }
    expect('diff' in view).toBe(false)
    await branch.close()
    await expect(view.fs.readFile({ path: 'a' })).rejects.toThrow(closed)
    await expect(branch.diff()).rejects.toThrow(closed)
    expect(() => branch.scope({})).toThrow(closed)
    await os.close()
    await expect(os.fork()).rejects.toThrow(closed)
  })
})

describe('diff', () => {
  test('counts the path and field lengths in the 16 MiB review limit', async () => {
    await using os = await Os.create({ programs: [fs()] })
    await using branch = await os.fork()
    // Two header words, three field lengths and the seven bytes of /work/a.
    const data = new Uint8Array((16 << 20) - 5 * 4 - 7)
    data[data.length - 1] = 255
    await branch.fs.writeFile({ path: 'a', data, mode: 'create' })
    const changes = await branch.diff()
    expect(changes.entries[0]!.after?.at(-1)).toBe(255)
    await branch.fs.appendFile({ path: 'a', data: 'x' })
    await expect(branch.diff()).rejects.toThrow(new Os.HostError('limit'))
    expect(await os.apply({ changes })).toStrictEqual({ status: 'committed' })
    const range = { length: 2, offset: BigInt(data.length - 1) }
    expect(await os.fs.readFile({ path: 'a', range })).toStrictEqual(Uint8Array.of(255))
  })

  test('refuses review when a write-only grant hides the original bytes', async () => {
    await using os = await Os.create({
      files: { '/work/a': 'private' },
      permissions: { write: ['/work/a'] },
      programs: [fs()],
    })
    await using branch = await os.fork()
    await branch.fs.writeFile({ path: 'a', data: 'X', mode: 'replace' })
    await expect(branch.diff()).rejects.toThrow(denied)
  })
})

describe('apply', () => {
  test('queues snapshots and publications with writes and replays the exact review', async () => {
    const store = memory()
    await using os = await Os.create({ programs: [fs()], store })
    const [, fork] = await Promise.all([os.fs.writeText({ path: 'a', text: 'A' }), os.fork()])
    await using branch = fork
    await branch.fs.appendFile({ path: 'a', data: 'B' })
    const changes = await branch.diff()
    await branch.fs.appendFile({ path: 'a', data: 'X' })
    const other = await branch.diff()
    await branch.close()
    changes.entries[0]!.after!.fill(0)
    expect(await os.apply({ changes: structuredClone(changes) })).toStrictEqual({
      status: 'conflict',
    })

    const request = { sequence: 1, stream: 'review' }
    const pending = os.apply({ changes, request })
    request.sequence = 7
    const [result] = await Promise.all([pending, os.fs.appendFile({ path: 'a', data: 'C' })])
    expect(result).toStrictEqual({ status: 'committed' })
    await using next = await Os.restore({ programs: [fs()], store })
    await expect(os.fork()).rejects.toThrow(lost)
    await expect(os.apply({ changes })).rejects.toThrow(lost)
    request.sequence = 1
    expect(await next.apply({ changes, request })).toStrictEqual({ status: 'committed' })
    await expect(next.apply({ changes: other, request })).rejects.toThrow(
      new Os.HostError('mismatch'),
    )
    expect((await next.fs.readText({ path: 'a' })).text).toBe('ABC')
  })

  test('rejects an ABA base even when the restored bytes match the review', async () => {
    const store = memory()
    await using os = await Os.create({ files: { '/work/a': 'A' }, programs: [fs()], store })
    await using branch = await os.fork()
    await branch.fs.rm({ path: 'a' })
    const changes = await branch.diff()
    for (const data of ['B', 'A']) await os.fs.writeFile({ path: 'a', data, mode: 'replace' })
    await using next = await Os.restore({ programs: [fs()], store })
    const request = { sequence: 1, stream: 'remove' }
    expect(await next.apply({ changes, request })).toStrictEqual({ status: 'conflict' })
    await using last = await Os.restore({ programs: [fs()], store })
    expect(await last.apply({ changes, request })).toStrictEqual({ status: 'conflict' })
    await using fresh = await last.fork()
    await fresh.fs.rm({ path: 'a' })
    await expect(last.apply({ changes: await fresh.diff(), request })).rejects.toThrow(
      new Os.HostError('mismatch'),
    )
    expect((await last.fs.readText({ path: 'a' })).text).toBe('A')
  })

  test('fences a failed SQLite apply and retries the review on the restored owner', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-fork-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await using os = await Os.create({ files: { '/work/a': 'A' }, programs: [fs()], store })
    await using branch = await os.fork()
    await branch.fs.rename({ path: 'a', to: 'b' })
    // Force one immutable batch to reach SQLite before the final transaction aborts.
    const data = new Uint8Array(257 * 4096)
    for (let i = 0; i < 256; i++) data[i * 4096] = i
    data[data.length - 1] = 99
    await branch.fs.writeFile({ path: 'large', mode: 'create', data })
    const changes = await branch.diff()
    const request = { sequence: 1, stream: 'move' }
    db.exec(`CREATE TEMP TRIGGER stop AFTER UPDATE ON zembed_heads
             BEGIN SELECT RAISE(ABORT, 'refuse publication'); END`)
    await expect(os.apply({ changes, request })).rejects.toThrow(new Os.HostError('uncertain'))
    db.exec('DROP TRIGGER stop')
    await expect(os.fork()).rejects.toThrow(lost)
    await expect(os.apply({ changes: { ...changes } })).rejects.toThrow(lost)
    await expect(os.fs.readFile({ path: 'b' })).rejects.toThrow(lost)

    await using next = await Os.restore({ programs: [fs()], store })
    expect((await next.fs.readText({ path: 'a' })).text).toBe('A')
    await expect(next.fs.readFile({ path: 'large' })).rejects.toThrow(new Os.HostError('not-found'))
    expect(await next.apply({ changes, request })).toStrictEqual({ status: 'committed' })
    await using last = await Os.restore({ programs: [fs()], store })
    await expect(last.fs.readFile({ path: 'a' })).rejects.toThrow(new Os.HostError('not-found'))
    expect((await last.fs.readText({ path: 'b' })).text).toBe('A')
    const range = { offset: BigInt(data.length - 1), length: 1 }
    expect(await last.fs.readFile({ path: 'large', range })).toStrictEqual(Uint8Array.of(99))
  })

  test('recovers a guarded edit after a separate review removes its path', async () => {
    const store = memory()
    await using os = await Os.create({ files: { '/work/a': 'A' }, programs: [fs()], store })
    const { file } = await os.fs.readText({ path: 'a' })
    const edit = { file, oldText: 'A', newText: 'B', request: { stream: 'edit', sequence: 1 } }
    const result = await os.fs.edit(edit)
    await using branch = await os.fork()
    await branch.fs.rm({ path: 'a' })
    expect(await os.apply({ changes: await branch.diff() })).toStrictEqual({ status: 'committed' })
    await using next = await Os.restore({ programs: [fs()], store })
    expect(await next.fs.edit(edit)).toStrictEqual(result)
    await expect(next.fs.edit({ ...edit, newText: 'C' })).rejects.toThrow(
      new Os.HostError('mismatch'),
    )
    await expect(next.fs.readFile({ path: 'a' })).rejects.toThrow(new Os.HostError('not-found'))
  })

  test('rejects prior reviews when SQLite reuses token one after recreation', async () => {
    using dir = Fs.mkdtempDisposableSync(Path.join(Host.tmpdir(), 'zembed-fork-'))
    using db = new DatabaseSync(Path.join(dir.path, 'files.db'))
    const store = sqlite(db, { key: crypto.getRandomValues(new Uint8Array(32)) })
    await using os = await Os.create({ files: { '/work/a': 'A' }, programs: [fs()], store })
    await using branch = await os.fork()
    await branch.fs.appendFile({ path: 'a', data: 'X' })
    const changes = await branch.diff()
    db.exec('DELETE FROM zembed_heads')
    await using next = await Os.create({ files: { '/work/a': 'A' }, programs: [fs()], store })
    await expect(os.fork()).rejects.toThrow(lost)
    await expect(os.apply({ changes })).rejects.toThrow(lost)
    expect(await next.apply({ changes })).toStrictEqual({ status: 'conflict' })
    expect((await next.fs.readText({ path: 'a' })).text).toBe('A')
    await using fresh = await next.fork()
    await fresh.fs.appendFile({ path: 'a', data: 'X' })
    expect(await next.apply({ changes: await fresh.diff() })).toStrictEqual({ status: 'committed' })
    await using last = await Os.restore({ programs: [fs()], store })
    expect((await last.fs.readText({ path: 'a' })).text).toBe('AX')
  })

  test('reviews removals and refuses publication until the last parent handle closes', async () => {
    await using os = await Os.create({
      files: { '/work/empty': '', '/work/src/z': 'Z' },
      programs: [fs()],
    })
    await using branch = await os.fork()
    await branch.fs.rm({ path: 'empty' })
    await branch.fs.rename({ path: 'src/z', to: 'a' })
    const changes = await branch.diff()
    const z = encoder.encode('Z')
    expect(changes.entries).toStrictEqual([
      { path: encoder.encode('/work/a'), before: null, after: z },
      { path: encoder.encode('/work/empty'), before: new Uint8Array(), after: null },
      { path: encoder.encode('/work/src/z'), before: z, after: null },
    ])
    await branch.fs.rm({ path: 'a' })
    const handle = await os.fs.open({ path: 'src/z' })
    const copy = await handle.dup()
    await handle.close()
    await expect(os.apply({ changes })).rejects.toThrow(new Os.HostError('unsupported'))
    expect(await copy.read({ length: 1 })).toStrictEqual(z)
    await copy.close()
    expect(await os.apply({ changes })).toStrictEqual({ status: 'committed' })
    expect(await os.fs.readFile({ path: 'a' })).toStrictEqual(z)
    for (const path of ['empty', 'src/z'])
      await expect(os.fs.readFile({ path })).rejects.toThrow(new Os.HostError('not-found'))
    await using next = await os.fork()
    await next.fs.rm({ path: 'a' })
    expect(await os.apply({ changes: await next.diff() })).toStrictEqual({ status: 'committed' })
    await expect(os.fs.open({ path: 'a' })).rejects.toThrow(new Os.HostError('not-found'))
  })

  test('publishes X after a later Y, edits to the public bytes and branch disposal', async () => {
    await using os = await Os.create({ files: { '/work/a': 'A' }, programs: [fs()] })
    await using branch = await os.fork()
    expect(await branch.diff()).toStrictEqual({ entries: [] })
    await branch.fs.writeFile({ path: 'a', data: 'X', mode: 'replace' })
    await branch.fs.writeText({ path: 'b', text: '' })
    const buffer = new Uint8Array(2)
    for (const [owner, byte] of [
      [branch, 88],
      [os, 65],
    ] as const) {
      const file = await owner.fs.open({ path: 'a' })
      expect(await file.readInto({ buffer })).toBe(1)
      expect([...buffer]).toStrictEqual([byte, 0])
      buffer[0] = 0
      await file.close()
    }
    const changes = await branch.diff()
    expect(changes.entries).toStrictEqual([
      { path: encoder.encode('/work/a'), before: encoder.encode('A'), after: encoder.encode('X') },
      { path: encoder.encode('/work/b'), before: null, after: new Uint8Array() },
    ])
    await branch.fs.writeFile({ path: 'a', data: 'Y', mode: 'replace' })
    const later = await branch.diff()
    expect(later.entries[0]!.after).toStrictEqual(encoder.encode('Y'))
    expect((await os.fs.readText({ path: 'a' })).text).toBe('A')
    changes.entries[0]!.after!.fill(90)
    changes.entries[0]!.before!.fill(90)
    changes.entries[0]!.path.fill(90)
    await branch.close()

    expect(await os.apply({ changes })).toStrictEqual({ status: 'committed' })
    expect((await os.fs.readText({ path: 'a' })).text).toBe('X')
    expect(await os.fs.readFile({ path: 'b' })).toStrictEqual(new Uint8Array())
    expect(await os.apply({ changes: later })).toStrictEqual({ status: 'conflict' })
  })

  test('rejects copied reviews, a different owner at the same revision and ABA', async () => {
    const files = { '/work/a': 'A' }
    await using os = await Os.create({ files, programs: [fs()] })
    await using other = await Os.create({ files, programs: [fs()] })
    await using branch = await os.fork()
    await branch.fs.appendFile({ path: 'a', data: 'X' })
    const changes = await branch.diff()
    expect(await other.apply({ changes })).toStrictEqual({ status: 'conflict' })
    expect(await os.apply({ changes: { ...changes } })).toStrictEqual({ status: 'conflict' })
    for (const data of ['B', 'A']) await os.fs.writeFile({ path: 'a', data, mode: 'replace' })
    expect(await os.apply({ changes })).toStrictEqual({ status: 'conflict' })
    expect((await os.fs.readText({ path: 'a' })).text).toBe('A')
    expect((await other.fs.readText({ path: 'a' })).text).toBe('A')
  })
})
