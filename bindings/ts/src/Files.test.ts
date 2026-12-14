/** Exercise private files through the public Wasm SDK. @module */
import { Os } from 'zembed/lite'
import { fs, javascript } from 'zembed/programs'

const denied = new Os.HostError('denied')

describe('glob and grep', () => {
  test('finds matches across pages, including a first byte at a line boundary', async () => {
    const path = '/work/lines'
    const data = 'x\n'.repeat(2047) + 'abcd\n' + ' '.repeat(125) + 'abcd'
    await using os = await Os.create({ files: { [path]: data }, programs: [fs()] })
    expect(await os.fs.grep({ path: '/work', text: 'abcd' })).toStrictEqual({
      matches: [
        { path, line: 2048, startByte: 4094, endByte: 4098 },
        { path, line: 2049, startByte: 4224, endByte: 4228 },
      ],
      truncated: false,
    })
  })

  test('bounds results and reports UTF-8 byte offsets within a scoped directory', async () => {
    await using os = await Os.create({
      files: {
        '/work/src/bin': new Uint8Array([97, 97, 255]),
        '/work/src/lib/a.ts': '猫\naaa aa',
        '/work/src2/a.ts': 'aa',
      },
      programs: [fs()],
    })
    const view = os.scope({ permissions: { read: ['/work/src'] } })
    const path = '/work/src/lib/a.ts'
    expect(await view.fs.glob({ path: 'src', pattern: '**/?.ts' })).toStrictEqual({
      paths: [path],
      truncated: false,
    })
    expect(await view.fs.glob({ maxEntries: 1, path: 'src', pattern: '**/?.ts' })).toStrictEqual({
      paths: [],
      truncated: true,
    })
    expect(await view.fs.grep({ maxBytes: 2, path: 'src', text: 'aa' })).toStrictEqual({
      matches: [],
      truncated: true,
    })
    const first = { endByte: 6, line: 2, path, startByte: 4 }
    expect(await view.fs.grep({ path: 'src', text: 'aa' })).toStrictEqual({
      matches: [first, { endByte: 10, line: 2, path, startByte: 8 }],
      truncated: false,
    })
    expect(await view.fs.grep({ maxResults: 1, path: 'src', text: 'aa' })).toStrictEqual({
      matches: [first],
      truncated: true,
    })
    await expect(view.fs.glob({ path: 'src2', pattern: '*' })).rejects.toThrow(denied)
    await expect(view.fs.grep({ path: 'src2', text: 'aa' })).rejects.toThrow(denied)
    await expect(view.fs.glob({ maxBytes: -1, path: 'src', pattern: '*' })).rejects.toThrow(
      new Os.HostError('invalid-range'),
    )
  })
})

describe('applyPatch', () => {
  test('commits both files once or leaves the observation valid', async () => {
    await using os = await Os.create({
      files: { '/work/a': 'one\n', '/work/b': 'two\n' },
      programs: [fs()],
    })
    const { file } = await os.fs.readText({ path: 'a' })
    const patch =
      '--- a/a\n+++ b/a\n@@ -1,1 +1,1 @@\n-one\n+1\n' +
      '--- a/b\n+++ b/b\n@@ -1,1 +1,1 @@\n-two\n+2\n'
    const change = { ifVersion: file.version, patch, path: '/work' }
    const view = os.scope({ permissions: { read: ['/work'], write: ['/work/a'] } })
    await expect(view.fs.applyPatch(change)).rejects.toThrow(denied)
    expect(await os.fs.applyPatch({ ...change, patch: 'bad' })).toStrictEqual({
      status: 'invalid-patch',
    })
    expect(await os.fs.applyPatch({ ...change, patch: patch.replace('two', 'bad') })).toStrictEqual(
      {
        status: 'no-match',
      },
    )
    expect((await os.fs.readText({ path: 'a' })).file).toStrictEqual(file)
    const result = await os.fs.applyPatch(change)
    const a = await os.fs.readText({ path: 'a' })
    expect(result).toStrictEqual({
      paths: ['/work/a', '/work/b'],
      status: 'committed',
      version: a.file.version,
    })
    expect(a.text).toBe('1\n')
    expect((await os.fs.readText({ path: 'b' })).text).toBe('2\n')
    expect(await os.fs.applyPatch(change)).toStrictEqual({ status: 'conflict' })
  })
})

describe('open', () => {
  test('fills only the requested view across slabs without lending storage', async () => {
    const start = 48 * 4096 - 2
    const data = new Uint8Array(start + 5)
    data.set([11, 22, 33, 44, 55], start)
    await using os = await Os.create({ files: { '/work/a': data }, programs: [fs()] })
    const file = await os.fs.open({ path: 'a' })
    const offset = BigInt(start)
    const owned = await file.read({ length: 5, offset })
    const bytes = new Uint8Array(9).fill(99)
    const buffer = bytes.subarray(1, 8)
    // A caller method must not intercept a view of private Wasm memory.
    Object.defineProperties(buffer, {
      byteLength: { value: 1 },
      set: {
        value: () => {
          throw Error('Caller set')
        },
      },
    })
    expect(await file.readInto({ buffer, offset })).toBe(5)
    expect([...bytes]).toStrictEqual([99, 11, 22, 33, 44, 55, 99, 99, 99])
    buffer.fill(0)
    expect([...owned]).toStrictEqual([11, 22, 33, 44, 55])
    expect(await os.fs.readFile({ path: 'a' })).toStrictEqual(data)
    await file.close()
  })

  test('shares a cursor across duplicates but not positional reads or another owner', async () => {
    await using os = await Os.create({ files: { '/work/a': 'abc' }, programs: [fs()] })
    await using other = await Os.create({ files: { '/work/a': 'xyz' }, programs: [fs()] })
    const view = os.scope({ permissions: { read: ['/work/a'] } })
    const file = await view.fs.open({ path: 'a' })
    const peer = await other.fs.open({ path: 'a' })
    const dup = await file.dup()
    const buffer = new Uint8Array(3).fill(42)
    const detached = new Uint8Array(1)
    detached.buffer.transfer()
    const invalid = new Os.HostError('invalid-range')
    const resizable = new ArrayBuffer(4, { maxByteLength: 8 })
    const stale = new Uint8Array(resizable, 2)
    resizable.resize(1)
    await expect(file.readInto({ buffer: stale })).rejects.toThrow(invalid)
    // @ts-expect-error Only byte views can receive data.
    await expect(file.readInto({ buffer: new Uint16Array(1) })).rejects.toThrow(invalid)
    await expect(file.readInto({ buffer: detached })).rejects.toThrow(invalid)
    await expect(file.readInto({ buffer, offset: -1n })).rejects.toThrow(invalid)
    expect(await file.readInto({ buffer: buffer.subarray(0, 0) })).toBe(0)
    expect(await dup.readInto({ buffer, offset: 2n })).toBe(1)
    expect([...buffer]).toStrictEqual([99, 42, 42])
    expect(await file.read({ length: 1 })).toStrictEqual(new Uint8Array([97]))
    expect(await dup.read({ length: 1, offset: 0n })).toStrictEqual(new Uint8Array([97]))
    expect(await dup.read({ length: 1, offset: 2n ** 54n })).toStrictEqual(new Uint8Array())
    expect(await peer.read({ length: 1 })).toStrictEqual(new Uint8Array([120]))
    await peer.close()
    await file.close()
    await expect(file.read({ length: 1 })).rejects.toThrow(new Os.HostError('not-found'))
    await expect(file.readInto({ buffer })).rejects.toThrow(new Os.HostError('not-found'))
    expect(await dup.readInto({ buffer })).toBe(2)
    expect(await dup.readInto({ buffer })).toBe(0)
    expect([...buffer]).toStrictEqual([98, 99, 42])
    await dup.close()
  })

  test('checks both rename grants and retains a file after unlink and name reuse', async () => {
    await using os = await Os.create({ files: { '/work/a': 'old' }, programs: [fs()] })
    const view = os.scope({ permissions: { write: ['/work/a'] } })
    const writer = os.scope({ permissions: { read: ['/work/b'], write: ['/work'] } })
    await expect(writer.fs.rename({ path: 'a', to: 'b' })).rejects.toThrow(denied)
    const path = new Uint8Array([255])
    await expect(view.fs.open({ path: 'a' })).rejects.toThrow(denied)
    await expect(view.fs.rename({ path: 'a', to: path })).rejects.toThrow(denied)
    const file = await os.fs.open({ path: 'a' })
    await os.fs.rename({ path: 'a', to: path })
    await expect(view.fs.rename({ path, to: 'a' })).rejects.toThrow(denied)
    await expect(view.fs.rm({ path })).rejects.toThrow(denied)
    await os.fs.rm({ path })
    await expect(os.fs.open({ path })).rejects.toThrow(new Os.HostError('not-found'))
    await os.fs.writeFile({ data: 'new', mode: 'create', path })
    expect(await file.read({ length: 3 })).toStrictEqual(new Uint8Array([111, 108, 100]))
    await file.close()
  })
})

describe('scope', () => {
  test('checks each grant on a hot path and rereads mutable path bytes', async () => {
    await using os = await Os.create({
      files: { '/work/a': 'A', '/work/b': 'B' },
      programs: [fs()],
    })
    const a = os.scope({ permissions: { read: ['/work/a'], write: ['/work/a'] } })
    const b = os.scope({ permissions: { read: ['/work/b'], write: ['/work/b'] } })

    await a.fs.appendFile({ path: 'a', data: '1' })
    await expect(b.fs.appendFile({ path: 'a', data: '2' })).rejects.toThrow(denied)
    expect((await a.fs.readText({ path: 'a' })).text).toBe('A1')
    await expect(b.fs.readFile({ path: 'a' })).rejects.toThrow(denied)

    const path = new Uint8Array([97])
    expect(await os.fs.readFile({ path })).toStrictEqual(new Uint8Array([65, 49]))
    path[0] = 98
    expect(await os.fs.readFile({ path })).toStrictEqual(new Uint8Array([66]))
  })

  test('captures policy and seed data before loading either program', async () => {
    const read = ['/work/src']
    const seed = new Uint8Array([65])
    const opening = Os.create({
      cwd: '/work/src',
      files: { '/work/src/x': seed, '/work/src2/x': 'B' },
      permissions: { read, write: ['/work/src'] },
      programs: [fs(), javascript()],
    })
    read[0] = '/work'
    seed[0] = 66
    await using os = await opening
    expect(os.capabilities).toStrictEqual({
      hostTools: [],
      languages: ['js'],
      net: { hosts: [], methods: [] },
    })
    const view = os.scope({ permissions: { read: ['/work/src/x'] }, programs: ['fs'] })
    const { file, text } = await view.fs.readText({ path: 'x' })
    expect(text).toBe('A')
    expect(file.path).toBe('/work/src/x')
    for (const path of ['/work/src2/x', '../src/x', '/work/src/../../etc/hosts', '/workbench/x'])
      await expect(os.fs.readFile({ path })).rejects.toThrow(denied)
    await expect(view.fs.edit({ file, oldText: 'A', newText: 'Z' })).rejects.toThrow(denied)
    await expect(view.js.exec({ source: 'text(1)' })).rejects.toThrow(denied)
    expect(() => view.scope({ permissions: { read: ['/work/src'] } })).toThrow(denied)
    const js = os.scope({ programs: ['js'] })
    expect(() => js.scope({ programs: ['fs'] })).toThrow(denied)
    await expect(js.fs.readFile({ path: 'x' })).rejects.toThrow(denied)
    expect(await js.js.exec({ source: 'text(typeof globalThis.fs)' })).toStrictEqual({
      code: 0,
      output: [{ text: 'undefined', type: 'text' }],
      status: 'exited',
    })
  })

  test('rejects invalid seeds, missing parents and malformed paths', async () => {
    await expect(Os.create({ files: { '/tmp/bad': 'x' }, programs: [fs()] })).rejects.toThrow(
      denied,
    )
    await expect(
      Os.create({ files: { '/work/a': 'a', '/work/a/b': 'b' }, programs: [fs()] }),
    ).rejects.toThrow(new Os.HostError('invalid-path'))
    await using os = await Os.create({ programs: [fs()] })
    expect('js' in os).toBe(false)
    for (const path of ['', 'a\0b', 'x//y', 'x/./y', 'x\\y'])
      await expect(os.fs.writeText({ path, text: 'x' })).rejects.toThrow(
        new Os.HostError('invalid-path'),
      )
    await expect(os.fs.appendFile({ path: 'missing/log', data: 'x' })).rejects.toThrow(
      new Os.HostError('not-found'),
    )
    expect(() => os.scope({ permissions: { read: ['/work\0/tmp'] } })).toThrow(
      new Os.HostError('invalid-path'),
    )
  })
})

describe('edit', () => {
  test('keeps byte and line offsets across a front deletion, regrowth and append', async () => {
    const path = 'doc'
    const first = 'a'.repeat(4095) + '\n'
    const second = 'b'.repeat(4095) + '\n'
    const tail = 'tail\n'.repeat(40000)
    await using os = await Os.create({
      files: { '/work/doc': first + second + tail },
      programs: [fs()],
    })

    const line = await os.fs.readText({ path, startLine: 2, lineCount: 1 })
    const edit = { file: line.file, oldText: second, newText: '' }
    expect((await os.fs.edit(edit)).status).toBe('committed')
    expect(await os.fs.edit(edit)).toStrictEqual({ status: 'conflict' })
    const next = await os.fs.readText({ path, startLine: 2, lineCount: 1 })
    expect(next.file.startByte).toBe(4096)
    expect(next.text).toBe('tail\n')

    const added = '猫\n'.repeat(1024)
    const grow = { file: next.file, oldText: 'tail', newText: added + 'tail' }
    expect((await os.fs.edit(grow)).status).toBe('committed')
    await os.fs.appendFile({ path, data: 'end' })
    const end = await os.fs.readText({ path, startLine: 41026 })
    expect(end.file.startByte).toBe(208192)
    expect(end.text).toBe('end')
    expect((await os.fs.readText({ path })).text).toBe(first + added + tail + 'end')
  })

  test('preserves cross-page UTF-8, CRLF, and untouched suffix pages through growth and shrink', async () => {
    const head = '\ufeff' + 'a'.repeat(4090) + '\r\n'
    const tail = 't\n'.repeat(6000) + 'end'
    const path = 'doc'
    await using os = await Os.create({
      files: { '/work/doc': head + '猫\r\n' + tail },
      programs: [fs()],
    })
    const line = await os.fs.readText({ path, startLine: 2, lineCount: 1 })
    expect(line).toStrictEqual({
      file: {
        startByte: 4095,
        endByte: 4100,
        whole: false,
        path: '/work/doc',
        version: expect.any(String),
      },
      lineCount: 1,
      startLine: 2,
      text: '猫\r\n',
      truncated: false,
    })
    const grown = 'b'.repeat(8193) + '\nY'
    expect((await os.fs.edit({ file: line.file, oldText: '猫', newText: grown })).status).toBe(
      'committed',
    )
    expect((await os.fs.readText({ path, startLine: 6004 })).text).toBe('end')
    const next = await os.fs.readText({ path, startLine: 2, lineCount: 2 })
    expect(next.text).toBe(grown + '\r\n')
    expect((await os.fs.edit({ file: next.file, oldText: grown, newText: '' })).status).toBe(
      'committed',
    )
    expect((await os.fs.readText({ path })).text).toBe(head + '\r\n' + tail)
    expect((await os.fs.readText({ path, startLine: 6003 })).text).toBe('end')
    expect((await os.fs.readText({ path, startLine: 6004 })).lineCount).toBe(0)
  })

  test('replaces only exact matches after a long shared prefix', async () => {
    // Both suffixes have fingerprint 68336635 in base 16777619 modulo 2^32.
    const prefix = 'a'.repeat(7333)
    const oldText = prefix + '1220lnd'
    const keep = 'a'.repeat(131072) + '12i6ueu'
    await using os = await Os.create({
      files: { '/work/log': `${keep}:${oldText}:${oldText}` },
      programs: [fs()],
    })
    const { file } = await os.fs.readText({ path: 'log' })
    if (!file.whole) throw Error('Expected the whole file.')
    const result = await os.fs.edit({ file, newText: '雪', oldText, replaceAll: true })
    expect(result.status).toBe('committed')
    expect((await os.fs.readText({ path: 'log' })).text).toBe(`${keep}:雪:雪`)
  })

  test('checks machine identity, freshness, range and coverage before changing bytes', async () => {
    const path = 'a'
    await using os = await Os.create({ files: { '/work/a': 'aaa\naaa' }, programs: [fs()] })
    await using other = await Os.create({ files: { '/work/a': 'aaa\naaa' }, programs: [fs()] })
    const { file } = await os.fs.readText({ path })
    if (!file.whole) throw Error('Expected the whole file.')
    const edit = { file, oldText: 'aa', newText: 'bb' }
    expect(await other.fs.edit(edit)).toStrictEqual({ status: 'conflict' })
    expect(await os.fs.edit(edit)).toStrictEqual({ status: 'ambiguous' })
    expect(await os.fs.edit({ ...edit, oldText: 'z' })).toStrictEqual({ status: 'no-match' })
    const partial = await os.fs.readText({ path, lineCount: 1 })
    const forged = { ...partial.file, whole: true as const }
    await expect(os.fs.writeText({ file: forged, text: 'lost' })).rejects.toThrow(
      new Os.HostError('invalid-range'),
    )
    await expect(os.fs.edit({ ...edit, file: forged, replaceAll: true })).rejects.toThrow(
      new Os.HostError('invalid-range'),
    )
    await expect(os.fs.edit({ ...edit, oldText: '' })).rejects.toThrow(
      new Os.HostError('invalid-text'),
    )
    expect((await os.fs.edit({ ...edit, replaceAll: true })).status).toBe('committed')
    const after = await os.fs.readText({ path })
    expect(after.text).toBe('bba\nbba')
    await os.fs.writeText({ path: 'b', text: 'peer' })
    expect(await os.fs.edit({ file: after.file, oldText: 'z', newText: 'y' })).toStrictEqual({
      status: 'conflict',
    })
    expect(await os.fs.writeText({ path, text: 'x' })).toStrictEqual({ status: 'conflict' })
  })

  test('an absolute observation survives a change of directory, but not a racing edit', async () => {
    await using os = await Os.create({
      files: { '/work/a/log': 'A', '/work/b/log': 'B' },
      programs: [fs()],
    })
    const a = os.scope({ cwd: '/work/a' })
    const b = os.scope({ cwd: '/work/b' })
    const { file } = await a.fs.readText({ path: 'log' })
    const results = await Promise.all(
      ['Y', 'Z'].map((newText) => b.fs.edit({ file, oldText: 'A', newText })),
    )
    expect(results.map((r) => r.status)).toStrictEqual(['committed', 'conflict'])
    expect((await a.fs.readText({ path: 'log' })).text).toBe('Y')
    expect((await b.fs.readText({ path: 'log' })).text).toBe('B')
    await os.close()
    await expect(a.fs.readFile({ path: 'log' })).rejects.toThrow(new Os.HostError('closed'))
  })
})

describe('readFile', () => {
  test('returns owned binary ranges, checks text separately and handles split code points', async () => {
    await using os = await Os.create({ programs: [fs()] })
    const path = new Uint8Array([255])
    const data = new Uint8Array([0, 255, 254])
    expect(await os.fs.writeFile({ path, data, mode: 'create' })).toStrictEqual({
      paths: [new Uint8Array([47, 119, 111, 114, 107, 47, 255])],
      status: 'committed',
      version: expect.any(String),
    })
    expect(await os.fs.writeFile({ path, data: '', mode: 'create' })).toStrictEqual({
      status: 'conflict',
    })
    const copy = await os.fs.readFile({ path, range: { offset: 1n, length: 9 } })
    expect(copy).toStrictEqual(new Uint8Array([255, 254]))
    expect(await os.fs.readFile({ path, range: { offset: 2n ** 54n, length: 1 } })).toStrictEqual(
      new Uint8Array(),
    )
    await os.fs.writeFile({ path, data: '', mode: 'replace' })
    expect(copy).toStrictEqual(new Uint8Array([255, 254]))
    expect(await os.fs.readFile({ path })).toStrictEqual(new Uint8Array())
    await os.fs.appendFile({ path: 'x', data: new Uint8Array([0xc3]) })
    await expect(os.fs.readText({ path: 'x' })).rejects.toThrow(new Os.HostError('invalid-text'))
    const appended = await os.fs.appendFile({ path: 'x', data: new Uint8Array([0xa9]) })
    const { file, text } = await os.fs.readText({ path: 'x' })
    expect(text).toBe('é')
    expect(appended).toStrictEqual({
      paths: [new TextEncoder().encode('/work/x')],
      status: 'committed',
      version: file.version,
    })
    // The invalid byte lies outside the requested line, at the end of an ASCII run.
    const invalid = new Uint8Array(128).fill(65)
    invalid[1] = 10
    invalid[127] = 255
    await os.fs.writeFile({ path: 'x', data: invalid, mode: 'replace' })
    await expect(os.fs.readText({ path: 'x', lineCount: 1 })).rejects.toThrow(
      new Os.HostError('invalid-text'),
    )
    await expect(os.fs.readText({ path: 'x', startLine: 0 })).rejects.toThrow(
      new Os.HostError('invalid-range'),
    )
    await expect(os.fs.readFile({ path, range: { offset: -1n, length: 2 } })).rejects.toThrow(
      new Os.HostError('invalid-range'),
    )
  })

  test('leaves the old observation valid when a write exceeds the file limit', async () => {
    await using os = await Os.create({ programs: [fs()] })
    const path = 'limit'
    await os.fs.appendFile({ path, data: 'a\n'.repeat(8 << 20) })
    const last = await os.fs.readText({ path, startLine: 8 << 20, lineCount: 1 })
    expect(last.text).toBe('a\n')
    await expect(os.fs.appendFile({ path, data: 'b' })).rejects.toThrow(new Os.HostError('limit'))
    await expect(os.fs.edit({ file: last.file, oldText: 'a', newText: 'bb' })).rejects.toThrow(
      new Os.HostError('limit'),
    )
    expect((await os.fs.edit({ file: last.file, oldText: 'a', newText: 'c' })).status).toBe(
      'committed',
    )
    expect(await os.fs.readFile({ path, range: { offset: 16777213n, length: 8 } })).toStrictEqual(
      new Uint8Array([10, 99, 10]),
    )
  })
})

describe('writeFile', () => {
  test('copies a sliced input across disjoint pages without calling the owner', async () => {
    await using os = await Os.create({
      files: { '/work/log': 'old', '/work/peer': 'keep' },
      programs: [fs()],
    })
    const path = 'log'
    const { file } = await os.fs.readText({ path })
    const expected = 'a'.repeat(4095) + '\nb\n' + 'c'.repeat(200000) + '\nend'
    const bytes = new TextEncoder().encode('xx' + expected + 'yy')
    const data = bytes.subarray(2, -2)
    for (const key of ['buffer', 'byteLength', 'byteOffset', 'length', 'subarray'])
      Object.defineProperty(data, key, {
        get() {
          throw Error('Unexpected callback during a write.')
        },
      })
    const readOnly = os.scope({ permissions: { read: ['/work'] } })
    await expect(readOnly.fs.writeFile({ data, mode: 'replace', path })).rejects.toThrow(denied)
    expect((await os.fs.readText({ path })).file).toStrictEqual(file)

    const pending = os.fs.writeFile({ data, mode: 'replace', path })
    bytes.fill(0)
    const result = await pending
    if (result.status !== 'committed') throw Error('Unexpected conflict.')
    expect((await os.fs.readText({ path, startLine: 2, lineCount: 1 })).text).toBe('b\n')
    expect((await os.fs.readText({ path })).text).toBe(expected)
    expect((await os.fs.readText({ path: 'peer' })).text).toBe('keep')
    expect(await os.fs.edit({ file, oldText: 'old', newText: 'lost' })).toStrictEqual({
      status: 'conflict',
    })

    result.paths[0]!.fill(0)
    const next = await os.fs.appendFile({ path, data: '' })
    expect(next.paths).toStrictEqual([new TextEncoder().encode('/work/log')])
  })
})
