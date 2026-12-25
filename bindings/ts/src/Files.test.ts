/** Exercise private files through the public Wasm SDK. @module */
import { github } from 'zembed/backends'
import { Runtime } from 'zembed/lite'
import { memory } from 'zembed/stores'
import type { Files } from 'zembed'
import { fs, javascript, sh } from 'zembed/tools'

const denied = new Runtime.HostError('denied')
const encoder = new TextEncoder()

describe('shared volume', () => {
  test('shares files across nested modules, sync Node, manual cells and sessions', async () => {
    await using box = await Runtime.create({ tools: [fs(), javascript({ lib: ['node'] })] })
    await box.fs.writeFile('price', '21')
    const run = await box.js.exec(`
      import {fs,js} from 'zembed'
      const child=await js.exec('import {readFile} from "node:fs/promises"; text(await readFile("price","utf8"))')
      if(child.status!=='ok')throw new Error(child.status)
      await fs.writeFile('total',String(2*Number(child.output[0].text)))
      globalThis.saved=1
    `)
    expect(run).toStrictEqual({ status: 'ok', logs: [], output: [], stored: {} })
    expect(await box.fs.readFile('total', 'utf8')).toBe('42')
    // A fresh run draws Node's crypto bytes from host entropy, as a session does.
    const bytes = await box.js.exec(`text(require('node:crypto').randomBytes(4).length)`)
    expect(bytes.output).toStrictEqual([{ text: '4', type: 'text' }])
    expect((await box.js.exec(`require('fs').appendFileSync('total',typeof saved)`)).status).toBe(
      'ok',
    )
    expect(await box.fs.readFile('total', 'utf8')).toBe('42undefined')
    // UTF-8 text keeps a leading BOM, as Node, Rust and Zig keep it.
    await box.fs.writeFile('bom', '\uFEFFx')
    expect(await box.fs.readFile('bom', 'utf8')).toBe('\uFEFFx')
    const session = box.js.session.create()
    try {
      const denied = await session.exec(`text('unexpected'); import {fs} from 'zembed'`, {
        tools: ['js'],
      })
      expect(denied.output).toStrictEqual([])
      expect(
        (
          await session.exec(
            `text([typeof fs, ...Object.keys(await import('zembed'))].join(','))`,
            {
              tools: ['js'],
            },
          )
        ).output,
      ).toStrictEqual([{ type: 'text', text: 'undefined,js' }])
      expect(
        (await session.exec(`text(tools.fs === (await import('zembed')).fs)`)).output,
      ).toStrictEqual([{ type: 'text', text: 'true' }])
      await session.exec(`globalThis.node=require('node:fs'); node.writeFileSync('x','A')`)
      await session.exec(`node.writeFileSync('x','B')`, { tools: ['js'] })
      expect(await box.fs.readFile('x', 'utf8')).toBe('A')
    } finally {
      session.close()
    }
    const cell = box.js.spawn(`require('fs').appendFileSync('x','C')`)
    cell.close()
    expect(await box.fs.readFile('x', 'utf8')).toBe('AC')
    const listing = await box.js.exec(`
      const node = require('node:fs')
      node.mkdirSync('a/b', { recursive: true })
      text(node.readdirSync('a', { withFileTypes: true })[0].isDirectory())
      node.rmSync('a', { recursive: true })
    `)
    expect(listing.output).toStrictEqual([{ type: 'text', text: 'true' }])
    await expect(box.fs.access('a')).rejects.toMatchObject({ code: 'not-found' })
    await using other = await Runtime.create({ tools: [fs()] })
    await expect(other.fs.access('total')).rejects.toMatchObject({ code: 'not-found' })
  })

  test('serves fs, guest tools.fs and Node fs from one backend', async () => {
    const entries = new Map<string, Uint8Array | 'directory'>()
    const fail = (code: string) => Object.assign(new Error(code), { code })
    const parent = (path: string) => path.slice(0, path.lastIndexOf('/')) || '/'
    let offline = false
    const backend: Files.Backend = {
      list: (path) =>
        [...entries]
          .filter(([key]) => parent(key) === path)
          .map(([key, value]) => ({
            name: key.slice(key.lastIndexOf('/') + 1),
            type: value === 'directory' ? 'directory' : 'file',
          })),
      mkdir: (path) => void entries.set(path, 'directory'),
      read(path) {
        const value = entries.get(path)
        if (value === undefined) throw fail('ENOENT')
        if (value === 'directory') throw fail('EISDIR')
        return value
      },
      remove: (path) => void entries.delete(path),
      rename(path, target) {
        for (const [key, value] of Array.from(entries))
          if (key === path || key.startsWith(path + '/')) {
            entries.delete(key)
            entries.set(target + key.slice(path.length), value)
          }
      },
      stat(path) {
        if (offline) throw new Error('offline')
        if (path === '/') return { size: 0, type: 'directory' }
        const value = entries.get(path)
        if (value === undefined) throw fail('ENOENT')
        return value === 'directory'
          ? { size: 0, type: 'directory' }
          : { size: value.length, type: 'file' }
      },
      write: (path, data) => void entries.set(path, data),
    }
    await expect(
      Runtime.create({ store: memory(), tools: [fs({ backend })] }),
    ).rejects.toMatchObject({ code: 'unsupported' })
    await using box = await Runtime.create({
      clock,
      files: { '/work/seed': 'S' },
      tools: [fs({ backend }), javascript({ lib: ['node'] })],
    })
    expect(entries.get('/seed')).toStrictEqual(new TextEncoder().encode('S'))
    const run = await box.js.exec(`
      await tools.fs.mkdir('src/docs', { recursive: true })
      await tools.fs.writeFile('src/a', 'guest')
      const node = require('node:fs')
      node.renameSync('src/a', 'src/b')
      node.appendFileSync('src/b', '+node')
      text(JSON.stringify([node.readdirSync('src'), await tools.fs.readFile('seed', 'utf8')]))
    `)
    expect(run.output).toStrictEqual([{ text: '[["b","docs"],"S"]', type: 'text' }])
    // Keys hold paths relative to /work, and a write outside the runtime reaches the next read.
    expect([...entries.keys()].sort()).toStrictEqual(['/seed', '/src', '/src/b', '/src/docs'])
    expect(new TextDecoder().decode(entries.get('/src/b') as Uint8Array)).toBe('guest+node')
    entries.set('/seed', new TextEncoder().encode('outside'))
    expect(await box.fs.readFile('seed', 'utf8')).toBe('outside')
    // A backend keeps no metadata, so stat reports defaults at the runtime clock.
    expect(await box.fs.stat('seed')).toStrictEqual({
      atimeMs: now,
      birthtimeMs: now,
      ctimeMs: now,
      gid: 0,
      mode: 0o100644,
      mtimeMs: now,
      nlink: 1,
      size: 7,
      type: 'file',
      uid: 0,
    })
    expect((await box.fs.lstat('src')).mode).toBe(0o040755)
    for (const call of [
      () => box.fs.chmod('seed', 0o755),
      () => box.fs.chown('seed', 1, 1),
      () => box.fs.utimes('seed', 1, 1),
      () => box.fs.symlink('seed', 'l'),
      () => box.fs.link('seed', 'h'),
    ])
      await expect(call()).rejects.toMatchObject({ code: 'unsupported' })
    await expect(box.fs.readlink('seed')).rejects.toMatchObject({ code: 'invalid-path' })
    await box.fs.rm('src', { recursive: true })
    expect([...entries.keys()]).toStrictEqual(['/seed'])
    await expect(box.fs.access('src')).rejects.toMatchObject({ code: 'not-found' })
    // A throw without a filesystem code reports storage.
    entries.set('/seed', 'directory')
    await expect(box.fs.readFile('seed', 'utf8')).rejects.toMatchObject({ code: 'is-directory' })
    offline = true
    await expect(box.fs.readFile('seed', 'utf8')).rejects.toMatchObject({ code: 'storage' })
    offline = false
    entries.clear()
    // A backend can appear at the host's own path. A private tree cannot move.
    await using repo = await Runtime.create({
      files: { '/project/seed': '21' },
      tools: [fs({ backend, root: '/project' }), javascript({ lib: ['node'] })],
    })
    expect(repo.capabilities.cwd).toBe('/project')
    const moved = await repo.js.exec(`
      const node = require('node:fs')
      node.writeFileSync('out', String(2 * Number(node.readFileSync('/project/seed', 'utf8'))))
      text(JSON.stringify([process.cwd(), await tools.fs.realpath('out')]))
    `)
    expect(moved.output).toStrictEqual([{ text: '["/project","/project/out"]', type: 'text' }])
    expect(new TextDecoder().decode(entries.get('/out') as Uint8Array)).toBe('42')
    await expect(repo.fs.readFile('/work/out')).rejects.toMatchObject({ code: 'denied' })
    await expect(Runtime.create({ tools: [fs({ root: '/project' })] })).rejects.toMatchObject({
      code: 'unsupported',
    })
    await expect(
      Runtime.create({ tools: [fs({ backend, root: '/project/' })] }),
    ).rejects.toMatchObject({ code: 'invalid-path' })
  })

  test('routes each path to its longest whole-segment mount beside the tree', async () => {
    const app = tree({ '/a.ts': 'A' })
    const docs = tree({})
    await expect(
      Runtime.create({ store: memory(), tools: [fs({ mounts: { '/repo': app.backend } })] }),
    ).rejects.toMatchObject({ code: 'unsupported' })
    await expect(
      Runtime.create({
        tools: [fs({ backend: app.backend, mounts: { '/repo': app.backend } })],
      }),
    ).rejects.toMatchObject({ code: 'unsupported' })
    await using box = await Runtime.create({
      cwd: '/repos/app',
      files: { '/work/seed': 'S' },
      tools: [
        fs({ mounts: { '/repos/app': app.backend, '/repos/app/docs': docs.backend } }),
        javascript({ lib: ['node'] }),
      ],
    })
    expect(box.capabilities.permissions?.read).toStrictEqual([
      '/work',
      '/repos/app/docs',
      '/repos/app',
    ])
    expect(await box.fs.readFile('a.ts', 'utf8')).toBe('A')
    await box.fs.writeFile('docs/guide.md', 'D')
    expect([...docs.entries.keys()]).toStrictEqual(['/guide.md'])
    expect(await box.fs.readdir('/repos/app')).toStrictEqual(['a.ts', 'docs'])
    expect(await box.fs.readdir('/')).toStrictEqual(['repos', 'work'])
    // A rename across mounts fails before either side changes. A copy reads and writes.
    await expect(box.fs.rename('a.ts', '/work/a.ts')).rejects.toMatchObject({
      code: 'cross-device',
    })
    await box.fs.copyFile('docs/guide.md', '/work/guide.md')
    expect(await box.fs.readFile('/work/guide.md', 'utf8')).toBe('D')
    await expect(box.fs.rm('docs', { recursive: true })).rejects.toMatchObject({ code: 'busy' })
    await expect(box.fs.rename('/repos/app', '/repos/old')).rejects.toMatchObject({
      code: 'busy',
    })
    // `/repos/app` never serves `/repos/application`, and no path falls through.
    await expect(box.fs.writeFile('/repos/application', 'x')).rejects.toMatchObject({
      code: 'denied',
    })
    expect([...app.entries.keys()]).toStrictEqual(['/a.ts'])
    const run = await box.js.exec(`
      const codes = []
      const node = require('node:fs')
      for (const call of [
        () => tools.fs.rename('a.ts', '/work/a.ts'),
        () => tools.fs.rm('docs', { recursive: true }),
        () => node.renameSync('docs/guide.md', 'guide.md'),
        () => node.rmSync('/repos/app/docs', { recursive: true }),
      ])
        try { await call() } catch (e) { codes.push(e.code) }
      text(JSON.stringify([codes, node.readdirSync('/repos'), process.cwd()]))
    `)
    expect(run.output).toStrictEqual([
      { text: '[["EXDEV","EBUSY","EXDEV","EBUSY"],["app"],"/repos/app"]', type: 'text' },
    ])
    // A backend's own EXDEV and EBUSY reach the guest by name.
    app.failNext = 'EBUSY'
    await expect(box.fs.writeFile('b.ts', 'B')).rejects.toMatchObject({ code: 'busy' })
    // A backend whose host cannot store a name refuses it with EINVAL.
    app.failNext = 'EINVAL'
    await expect(box.fs.writeFile('b\\c.ts', 'B')).rejects.toMatchObject({
      code: 'invalid-path',
    })
  })

  test('applies a Hand edit at a shell wait without repeating the earlier append', async () => {
    const repo = tree({ '/order': '48' })
    const { list, read, stat } = repo.backend
    await using box = await Runtime.create({
      cwd: '/repo',
      tools: [fs({ mounts: { '/repo': { list, read, stat } } }), sh()],
    })
    const order = box.sh.spawn('printf +7 >> order; total && cat invoice')
    try {
      const wait = await order.next()
      expect(wait?.pending).toMatchObject([{ name: 'sh.command', input: { argv: ['total'] } }])
      await expect(order.checkpoint()).rejects.toMatchObject({ code: 'unsupported' })
      const edits = await box.fs.changes('/repo')
      expect(edits.files).toStrictEqual({ '/order': encoder.encode('48+7') })
      const reply = { ...edits, files: { ...edits.files, '/invoice': encoder.encode('55') } }
      expect(await box.fs.apply('/repo', reply, { base: edits })).toStrictEqual({
        paths: ['/invoice'],
        status: 'committed',
      })
      order.resolve({ id: wait!.pending[0]!.id, value: { status: 0 } })
      expect(await order.next()).toBeUndefined()
      expect(order.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: '55' })
      expect(await box.fs.readFile('order', 'utf8')).toBe('48+7')
      expect(repo.entries.get('/order')).toStrictEqual(encoder.encode('48'))
    } finally {
      order.close()
    }

    // A writable backend would publish the append outside the Brain's private edits.
    await using direct = await Runtime.create({
      cwd: '/repo',
      tools: [fs({ mounts: { '/repo': repo.backend } }), sh()],
    })
    expect(() => direct.sh.spawn('printf +7 >> order; total')).toThrow(
      expect.objectContaining({ code: 'unsupported' }),
    )
    expect(repo.entries.get('/order')).toStrictEqual(encoder.encode('48'))
  })

  test('restores the pinned overlay and applies a Hand reply before the script continues', async () => {
    const { list, read, stat } = tree({ '/order': '48', '/draft': 'old' }).backend
    const open = (version: string) =>
      Runtime.create({
        cwd: '/repo',
        tools: [fs({ mounts: { '/repo': { list, read, stat, version } } }), sh()],
      })
    await using first = await open('commit1')
    using order = first.sh.spawn('rm draft; printf +7 >> order; total && cat invoice')
    const { id } = (await order.next())!.pending[0]!
    const checkpoint = await order.checkpoint()
    const edits = await first.fs.changes('/repo')
    expect(edits.files).toStrictEqual({ '/order': encoder.encode('48+7') })
    expect(edits.deleted).toStrictEqual(['/draft'])
    expect(edits.version).toBe('commit1')

    await using changed = await open('commit2')
    expect(() => changed.sh.restore({ checkpoint })).toThrow(
      expect.objectContaining({ code: 'stale-snapshot' }),
    )
    await using next = await open('commit1')
    using resumed = next.sh.restore({ checkpoint, replies: [{ id, value: { status: 0 } }] })
    expect(await next.fs.changes('/repo')).toStrictEqual(edits)
    const reply = { ...edits, files: { ...edits.files, '/invoice': encoder.encode('55') } }
    // A reply from another backend revision conflicts and changes nothing.
    expect(
      await next.fs.apply('/repo', { ...reply, version: 'commit2' }, { base: edits }),
    ).toStrictEqual({ paths: [], status: 'conflict', version: 'commit1' })
    expect(await next.fs.changes('/repo')).toStrictEqual(edits)
    expect(await next.fs.apply('/repo', reply, { base: edits })).toStrictEqual({
      paths: ['/invoice'],
      status: 'committed',
      version: 'commit1',
    })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: '55' })
    expect(await next.fs.readFile('order', 'utf8')).toBe('48+7')

    await using other = await open('commit1')
    using stale = other.sh.restore({ checkpoint, replies: [{ id, value: { status: 0 } }] })
    await other.fs.writeFile('order', 'different')
    // The Hand left the order as its base showed it, so the newer edit stays.
    await other.fs.apply('/repo', reply, { base: edits })
    expect(await other.fs.readFile('order', 'utf8')).toBe('different')
    await expect(stale.next()).rejects.toMatchObject({ code: 'stale-snapshot' })
  })

  test('keeps the last partial page, hard links and guarded edits across a checkpoint', async () => {
    // The last word crosses the boundary between two leaves of 32 pages each.
    const prefix = 'a'.repeat(32 * 4096 - 2)
    const tools = [fs(), javascript()] as const
    await using first = await Runtime.create({ tools })
    await first.fs.writeFile('book', `${prefix}draft`)
    await first.fs.link('book', 'copy')
    using cell = first.js.spawn(`
      const { file } = await tools.fs.readText('book')
      const newText = await tools.review()
      return (await tools.fs.edit(file, { oldText: 'draft', newText })).status`)
    const { id } = (await cell.next())!.pending[0]!
    const checkpoint = await cell.checkpoint()
    await first.fs.appendFile('copy', '!')

    await using next = await Runtime.create({ tools })
    using resumed = next.js.restore({ checkpoint, replies: [{ id, value: 'final' }] })
    expect(await next.fs.readFile('book', 'utf8')).toBe(`${prefix}draft`)
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result).toMatchObject({ status: 'ok', value: 'committed' })
    expect((await next.fs.stat('copy')).nlink).toBe(2)
    expect(await next.fs.readFile('copy', 'utf8')).toBe(`${prefix}final`)
    expect(await first.fs.readFile('book', 'utf8')).toBe(`${prefix}draft!`)
  })

  test('fences a checkpoint when only the stored overlay advances', async () => {
    const { list, read, stat } = tree({ '/order': '48' }).backend
    const store = memory()
    const lower = { list, read, stat, version: 'base' }
    const tools = [fs({ mounts: { '/repo': lower } }), javascript()] as const
    await using first = await Runtime.create({ store, tools })
    using cell = first.js.spawn('await tools.review()')
    await cell.next()
    const checkpoint = await cell.checkpoint()
    await using second = await Runtime.restore({ store, tools })
    using restored = second.js.restore({ checkpoint })
    expect((await restored.next())?.pending).toMatchObject([{ name: 'review' }])
    await second.fs.writeFile('/repo/order', '55')
    expect(() => second.js.restore({ checkpoint })).toThrow(
      expect.objectContaining({ code: 'stale-snapshot' }),
    )
    await expect(cell.checkpoint()).rejects.toMatchObject({ code: 'ownership-lost' })
    expect(await second.fs.readFile('/repo/order', 'utf8')).toBe('55')
  })

  test('restores every stored overlay before any claims its head', async () => {
    const base = memory()
    const claims: string[] = []
    // A fresh cache misses each overlay's blocks, so the open refuses with `gap` and retries.
    const store: Runtime.Store = {
      ...base,
      compareExchange(options) {
        claims.push(options.id)
        return base.compareExchange(options)
      },
    }
    const readOnly = (seed: Record<string, string>) => {
      const { list, read, stat } = tree(seed).backend
      return { list, read, stat, version: 'base' }
    }
    const mounts = {
      '/repo': readOnly({ '/order': '48' }),
      '/docs': readOnly({ '/guide.md': 'G' }),
    }
    const tools = [fs({ mounts })] as const
    {
      await using first = await Runtime.create({ store, tools })
      await first.fs.writeFile('/repo/order', '55')
      await first.fs.writeFile('/docs/guide.md', 'H')
    }
    claims.length = 0
    await using next = await Runtime.restore({ store, tools })
    // One claim of each head: no proposal of a refused open reaches the store.
    expect(claims).toStrictEqual(['default\x1fmount:/repo', 'default\x1fmount:/docs', 'default'])
    expect(await next.fs.readFile('/repo/order', 'utf8')).toBe('55')
    expect(await next.fs.readFile('/docs/guide.md', 'utf8')).toBe('H')
    await next.fs.writeFile('/docs/guide.md', 'I')
    expect(claims.slice(3)).toStrictEqual(['default\x1fmount:/docs'])
  })

  test('keeps edits to a read-only backend in the private tree', async () => {
    const repo = tree({ '/a.ts': 'A', '/old.ts': 'O', '/docs/guide.md': 'G' })
    repo.entries.set('/docs', 'directory')
    const { list, read, stat } = repo.backend
    const lower: Files.Backend = {
      // Reads may answer later, as a remote repository does.
      list: async (path) => list(path),
      read,
      stat,
      version: 'c0ffee',
    }
    await using box = await Runtime.create({
      cwd: '/repo',
      tools: [fs({ mounts: { '/repo': lower } }), javascript({ lib: ['node'] })],
    })
    await box.fs.writeFile('a.ts', 'B')
    await box.fs.rm('old.ts')
    await box.fs.mkdir('new')
    await box.fs.rename('docs/guide.md', 'new/guide.md')
    // A directory the backend holds moves by redirect, so none of its files load.
    await box.fs.rename('docs', 'manual')
    const run = await box.js.exec(`
      const node = require('node:fs')
      node.appendFileSync('a.ts', '+node')
      const names = await require('node:fs/promises').readdir('.')
      text(JSON.stringify([names, node.existsSync('old.ts')]))
    `)
    expect(run.output).toStrictEqual([{ text: '[["a.ts","manual","new"],false]', type: 'text' }])
    expect(await box.fs.readFile('a.ts', 'utf8')).toBe('B+node')
    expect([...repo.entries.keys()].sort()).toStrictEqual([
      '/a.ts',
      '/docs',
      '/docs/guide.md',
      '/old.ts',
    ])
    const changes = await box.fs.changes('/repo')
    expect(changes).toStrictEqual({
      deleted: ['/docs', '/manual/guide.md', '/old.ts'],
      directories: ['/new'],
      files: { '/a.ts': encoder.encode('B+node'), '/new/guide.md': encoder.encode('G') },
      moved: { '/manual': '/docs' },
      version: 'c0ffee',
    })
    await expect(box.fs.changes('/work')).rejects.toMatchObject({ code: 'not-found' })
    // Another runtime over the same backend reaches the same view by applying the edits.
    await using copy = await Runtime.create({ tools: [fs({ mounts: { '/repo': lower } })] })
    const base = await copy.fs.changes('/repo')
    expect(await copy.fs.apply('/repo', changes, { base })).toStrictEqual({
      paths: ['/a.ts', '/docs', '/manual', '/manual/guide.md', '/new', '/new/guide.md', '/old.ts'],
      status: 'committed',
      version: 'c0ffee',
    })
    expect(await copy.fs.readdir('/repo')).toStrictEqual(['a.ts', 'manual', 'new'])
    expect(await copy.fs.readdir('/repo/manual')).toStrictEqual([])
    expect(await copy.fs.readFile('/repo/a.ts', 'utf8')).toBe('B+node')
    const reader = copy.scope({ permissions: { read: ['/repo'], write: [] } })
    await expect(reader.fs.apply('/repo', changes, { base })).rejects.toMatchObject({
      code: 'denied',
    })
    await expect(copy.fs.apply('/repo', { deleted: ['/'] }, { base })).rejects.toMatchObject({
      code: 'invalid-path',
    })
    // A store keeps the edits, so a restore finds them again.
    const store = memory()
    const tools = [fs({ mounts: { '/repo': lower } })] as const
    {
      await using first = await Runtime.create({ store, tools })
      await first.fs.writeFile('/repo/a.ts', 'kept')
      await first.fs.rm('/repo/old.ts')
    }
    await using next = await Runtime.restore({ store, tools })
    expect(await next.fs.readFile('/repo/a.ts', 'utf8')).toBe('kept')
    await expect(next.fs.access('/repo/old.ts')).rejects.toMatchObject({ code: 'not-found' })
  })

  test('keeps backend modes, times and links through the overlay', async () => {
    const repo = tree({
      '/latest': 'sql/q.sql',
      '/sql/deep/c.sql': 'select 2;\n',
      '/sql/q.sql': 'select 1;\n',
    })
    repo.entries.set('/sql', 'directory')
    repo.entries.set('/sql/deep', 'directory')
    const { list, read, stat } = repo.backend
    const reads: string[] = []
    // The backend reports one link, one executable and a time for every entry.
    const lower: Files.Backend = {
      list: (path) =>
        (list(path) as Files.Entry[]).map((entry) =>
          path === '/' && entry.name === 'latest' ? { ...entry, type: 'symlink' } : entry,
        ),
      read(path) {
        reads.push(path)
        return read(path)
      },
      stat(path) {
        const found = stat(path) as Files.Stat
        if (path === '/latest') return { ...found, type: 'symlink' }
        return { ...found, mode: path === '/sql/q.sql' ? 0o755 : undefined, mtimeMs: 1.7e12 }
      },
      version: 'v1',
    }
    const tools = [fs({ mounts: { '/repo': lower } }), javascript({ lib: ['node'] })] as const
    await using box = await Runtime.create({ cwd: '/repo', tools })
    expect(await box.fs.stat('sql/q.sql')).toMatchObject({ mode: 0o100755, mtimeMs: 1.7e12 })
    expect((await box.fs.lstat('latest')).mode).toBe(0o120777)
    expect(await box.fs.readlink('latest')).toBe('sql/q.sql')
    expect(await box.fs.readFile('latest', 'utf8')).toBe('select 1;\n')
    // A chmod copies the file up with its time.
    await box.fs.chmod('sql/q.sql', 0o600)
    expect(await box.fs.stat('sql/q.sql')).toMatchObject({ mode: 0o100600, mtimeMs: 1.7e12 })
    // Renaming the base directory loads none of its files, and a read loads only its own.
    reads.length = 0
    await box.fs.rename('sql', 'queries')
    expect(reads).toStrictEqual([])
    expect(await box.fs.readFile('queries/deep/c.sql', 'utf8')).toBe('select 2;\n')
    expect(reads).toStrictEqual(['/sql/deep/c.sql'])
    // A link may lead into the private tree. A rename out of the mount still refuses.
    await box.fs.writeFile('/work/todo', 'ship')
    await box.fs.symlink('/work/todo', 'todo')
    const run = await box.js.exec(`
      const node = require('node:fs')
      const codes = []
      try { node.renameSync('queries', '/work/queries') } catch (e) { codes.push(e.code) }
      text(JSON.stringify([node.readFileSync('todo', 'utf8'), codes, node.lstatSync('todo').isSymbolicLink()]))
    `)
    expect(run.output).toStrictEqual([{ text: '["ship",["EXDEV"],true]', type: 'text' }])
    const changes = await box.fs.changes('/repo')
    expect(changes).toStrictEqual({
      deleted: ['/sql'],
      directories: [],
      files: { '/queries/q.sql': encoder.encode('select 1;\n') },
      links: { '/todo': '/work/todo' },
      modes: { '/queries/q.sql': 0o600 },
      moved: { '/queries': '/sql' },
      version: 'v1',
    })
    // Another runtime over the same backend reaches the same view by applying the edits.
    await using copy = await Runtime.create({ cwd: '/repo', tools })
    reads.length = 0
    await copy.fs.apply('/repo', changes, { base: await copy.fs.changes('/repo') })
    expect(reads).toStrictEqual([])
    expect(await copy.fs.changes('/repo')).toStrictEqual(changes)
    expect((await copy.fs.stat('queries/q.sql')).mode).toBe(0o100600)
  })

  test('awaits a backend that answers later, and runs each of its calls once', async () => {
    const app = tree({ '/a.ts': 'A', '/c.ts': 'C', '/d.ts': 'D' })
    const calls: string[] = []
    const later = Object.fromEntries(
      Object.entries(app.backend).map(([name, method]) => [
        name,
        async (...args: [string, never]) => {
          calls.push(`${name} ${args[0]}`)
          await new Promise((resolve) => setTimeout(resolve, 1))
          if (args[0] === '/locked') throw Object.assign(new Error('EBUSY'), { code: 'EBUSY' })
          return (method as (...args: [string, never]) => unknown)(...args)
        },
      ]),
    ) as unknown as Files.Backend
    await using box = await Runtime.create({
      cwd: '/repo',
      tools: [fs({ mounts: { '/repo': later } }), javascript({ lib: ['node'] })],
    })
    expect(await box.fs.readFile('a.ts', 'utf8')).toBe('A')
    calls.length = 0
    await box.fs.writeFile('b.ts', 'B')
    expect(calls.filter((call) => call === 'write /b.ts')).toStrictEqual(['write /b.ts'])
    expect(new Set(calls).size).toBe(calls.length)
    expect(new TextDecoder().decode(app.entries.get('/b.ts') as Uint8Array)).toBe('B')
    // The retry after `pending` writes the bytes as they were at the call.
    const bytes = new TextEncoder().encode('Z')
    const writing = box.fs.writeFile('z.ts', bytes)
    bytes.fill(0)
    await writing
    expect(new TextDecoder().decode(app.entries.get('/z.ts') as Uint8Array)).toBe('Z')
    // Guest tools and node:fs/promises wait. A sync Node call waits inside the call.
    const run = await box.js.exec(`
      const node = require('node:fs')
      const out = [await tools.fs.readFile('b.ts', 'utf8')]
      out.push(await require('node:fs/promises').readFile('c.ts', 'utf8'))
      // A loaded answer serves sync calls until the next change.
      out.push(node.readFileSync('c.ts', 'utf8'), node.readFileSync('d.ts', 'utf8'))
      node.mkdirSync('e')
      out.push(node.statSync('e').isDirectory())
      text(JSON.stringify(out))
    `)
    expect(run.output).toStrictEqual([{ text: '["B","C","C","D",true]', type: 'text' }])
    expect(calls.filter((call) => call === 'mkdir /e')).toStrictEqual(['mkdir /e'])
    expect(calls.filter((call) => call === 'read /c.ts')).toStrictEqual(['read /c.ts'])
    // A rejected promise reports its code, as a throw does.
    await expect(box.fs.stat('locked')).rejects.toMatchObject({ code: 'busy' })
  })

  test('passes each change the operation ID of the guest call that makes it', async () => {
    const app = tree({})
    const seen: string[] = []
    const backend: Files.Backend = {
      ...app.backend,
      mkdir(path, change) {
        seen.push(`${change.operationId} mkdir ${path}`)
        return app.backend.mkdir!(path, change)
      },
      write(path, data, change) {
        seen.push(`${change.operationId} write ${path}`)
        return app.backend.write!(path, data, change)
      },
    }
    await using box = await Runtime.create({
      tools: [fs({ backend }), javascript({ lib: ['node'] })],
    })
    // Node changes number on in the cell, and `tools.fs` takes its call's ID.
    const cell = box.js.spawn(
      `const node = require('node:fs')
      node.writeFileSync('a', '1')
      await tools.fs.writeFile({ path: 'b', data: '2' })
      node.mkdirSync('d')`,
      { id: 'turn-t' },
    )
    expect(await cell.next()).toBeUndefined()
    // A host's own call is outside any journaled call.
    await box.fs.writeFile('e', '5')
    expect(seen).toStrictEqual([
      'turn-t#1 write /a',
      'turn-t/1 write /b',
      'turn-t#2 mkdir /d',
      ' write /e',
    ])
  })

  test('pins a GitHub repository at create and loads each blob once', async () => {
    // Replies written by hand from GitHub's REST and raw APIs. Each blob SHA is
    // `printf <bytes> | git hash-object --stdin`.
    const commit = '0123456789abcdef0123456789abcdef01234567'
    const api = 'https://api.github.com/repos/wevm/demo'
    const raw = `https://raw.githubusercontent.com/wevm/demo/${commit}`
    const blob = (path: string, sha: string, size: number) =>
      ({ mode: '100644', path, sha, size, type: 'blob' }) as const
    const replies: Record<string, string> = {
      [`${api}/commits/main`]: commit,
      [`${api}/git/trees/${commit}?recursive=1`]: JSON.stringify({
        sha: '2'.repeat(40),
        tree: [
          blob('README.md', '45b983be36b73c0788dc9cbcb76cbb80fc7bb057', 3),
          { mode: '040000', path: 'src', sha: '1'.repeat(40), type: 'tree' },
          blob('src/a.ts', '41715495f45f651e6cf7d38f58a3d512abcfa440', 19),
        ],
        truncated: false,
      }),
      [`${raw}/README.md`]: 'hi\n',
      [`${raw}/src/a.ts`]: 'export const a = 1\n',
    }
    const asked: string[] = []
    const auth: (string | null)[] = []
    const fetch = async (url: string | URL | Request, init?: RequestInit) => {
      asked.push(String(url))
      auth.push(new Headers(init?.headers).get('authorization'))
      const body = replies[String(url)]
      return new Response(body ?? 'Not Found', { status: body === undefined ? 404 : 200 })
    }
    const repo = github({ fetch, owner: 'wevm', preload: ['*.md'], ref: 'main', repo: 'demo' })
    await using box = await Runtime.create({
      cwd: '/repo',
      tools: [fs({ mounts: { '/repo': repo } }), javascript({ lib: ['node'] })],
    })
    // Create pinned the commit, loaded the tree, and preloaded the README.
    expect(asked).toStrictEqual([
      `${api}/commits/main`,
      `${api}/git/trees/${commit}?recursive=1`,
      `${raw}/README.md`,
    ])
    expect(auth).toStrictEqual([null, null, null])
    const run = await box.js.exec(`
      const node = require('node:fs')
      const out = [node.readdirSync('.').join(), node.readFileSync('README.md', 'utf8')]
      out.push(node.readFileSync('src/a.ts', 'utf8'))
      out.push(await require('node:fs/promises').readFile('src/a.ts', 'utf8'))
      out.push(node.readFileSync('src/a.ts', 'utf8'))
      text(JSON.stringify(out))
    `)
    expect(run.output).toStrictEqual([
      {
        text: '["README.md,src","hi\\n","export const a = 1\\n","export const a = 1\\n","export const a = 1\\n"]',
        type: 'text',
      },
    ])
    expect(asked.filter((url) => url === `${raw}/src/a.ts`)).toHaveLength(1)
    await box.fs.writeFile('README.md', 'edited')
    expect(await box.fs.changes('/repo')).toStrictEqual({
      deleted: [],
      directories: [],
      files: { '/README.md': encoder.encode('edited') },
      version: commit,
    })
    // A missing repository fails create, and a token travels as a bearer header.
    auth.length = 0
    const gone = github({ fetch, owner: 'wevm', repo: 'gone', token: 't0k' })
    await expect(
      Runtime.create({ tools: [fs({ mounts: { '/gone': gone } })] }),
    ).rejects.toMatchObject({ code: 'not-found' })
    expect(auth).toStrictEqual(['Bearer t0k'])
  })

  test('rejects relative, dotted and empty backend roots before creation', async () => {
    const entries = new Map<string, Uint8Array>()
    const missing = () => {
      throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
    }
    const backend: Files.Backend = {
      list: () => [],
      mkdir: missing,
      read: (path) => entries.get(path) ?? missing(),
      remove: missing,
      rename: missing,
      stat(path) {
        if (path === '/') return { size: 0, type: 'directory' }
        return { size: (entries.get(path) ?? missing()).length, type: 'file' }
      },
      write: (path, data) => void entries.set(path, data),
    }
    // The volume splits a root at each slash and refuses an empty, `.` or `..` part.
    for (const root of ['', '/', 'work', '/work/../etc', '/work/./a', '/work//a', '/a\\b', '/a\0b'])
      await expect(Runtime.create({ tools: [fs({ backend, root })] })).rejects.toMatchObject({
        code: 'invalid-path',
      })
    // @ts-expect-error Untyped callers can pass a root that is not a string.
    await expect(Runtime.create({ tools: [fs({ backend, root: 1 })] })).rejects.toMatchObject({
      code: 'unsupported',
    })
    await using nested = await Runtime.create({ tools: [fs({ backend, root: '/a/b' })] })
    await nested.fs.writeFile('out', 'B')
    expect([...entries.keys()]).toStrictEqual(['/out'])
    expect(await nested.fs.realpath('out')).toBe('/a/b/out')
  })

  test('rebinds Node to the new private volume and refuses sync writes to async stores', async () => {
    const tools = [fs(), javascript({ lib: ['node'] })] as const
    await using first = await Runtime.create({ tools, files: { '/work/n': 'old' } })
    const session = first.js.session.create()
    await session.exec(`globalThis.read=require('fs').readFileSync; text(read('n','utf8'))`)
    const snapshot = session.snapshot()
    session.close()
    await using second = await Runtime.create({ tools, files: { '/work/n': 'new' } })
    const restored = second.js.session.restore({ snapshot })
    try {
      expect((await restored.exec(`text(read('n','utf8'))`)).output).toStrictEqual([
        { type: 'text', text: 'new' },
      ])
    } finally {
      restored.close()
    }
    await using stored = await Runtime.create({ tools, store: memory() })
    // The core caches the store, so a synchronous write commits and the host sends it after the
    // step that made it.
    expect((await stored.js.exec(`require('fs').writeFileSync('n','sent')`)).status).toBe('ok')
    expect(await stored.fs.readFile('n', 'utf8')).toBe('sent')
    expect((await stored.js.exec(`await tools.fs.writeFile('n','saved')`)).status).toBe('ok')
    expect(await stored.fs.readFile('n', 'utf8')).toBe('saved')
  })

  test('checks both paths before rename and never reuses observations', async () => {
    await using box = await Runtime.create({ tools: [fs()] })
    await box.fs.mkdir('dir/sub', { recursive: true })
    await box.fs.writeFile('dir/sub/x.txt', 'hello')
    const { file } = await box.fs.readText('dir/sub/x.txt')
    await box.fs.cp('dir', 'copy', { recursive: true })
    expect(await box.fs.glob('**/*.txt')).toStrictEqual(['copy/sub/x.txt', 'dir/sub/x.txt'])
    const view = box.scope({ permissions: { read: ['/work'], write: ['/work/dir'] } })
    await expect(view.fs.rename('dir/sub/x.txt', 'copy/b')).rejects.toThrow(denied)
    expect(await box.fs.readdir('copy')).toStrictEqual(['sub'])
    await box.fs.rename('copy/sub/x.txt', 'dir/sub/x.txt')
    expect(await box.fs.edit(file, { oldText: 'hello', newText: 'lost' })).toStrictEqual({
      status: 'conflict',
    })
    const next = await box.fs.readText('dir/sub/x.txt')
    await box.fs.unlink('dir/sub/x.txt')
    await box.fs.writeFile('dir/sub/x.txt', 'hello')
    expect(await box.fs.edit(next.file, { oldText: 'hello', newText: 'lost' })).toStrictEqual({
      status: 'conflict',
    })
    const tmp = await box.fs.mkdtemp('run-')
    await box.fs.copyFile('dir/sub/x.txt', `${tmp}/y`)
    await box.fs.truncate(`${tmp}/y`, 2)
    expect(await box.fs.readFile(`${tmp}/y`, 'utf8')).toBe('he')
    const { size, type } = await box.fs.stat(`${tmp}/y`)
    expect({ size, type }).toStrictEqual({ size: 2, type: 'file' })
    expect(await box.fs.realpath('dir')).toBe('/work/dir')
    expect(await box.fs.readdir(tmp, { withFileTypes: true })).toStrictEqual([
      { name: 'y', type: 'file' },
    ])
    // rmdir refuses a file and a directory with entries unless recursive, as Zig and Rust do.
    await expect(box.fs.rmdir(`${tmp}/y`)).rejects.toMatchObject({ code: 'not-directory' })
    await expect(box.fs.rmdir(tmp)).rejects.toMatchObject({ code: 'not-empty' })
    await box.fs.mkdir(`${tmp}/empty`)
    await box.fs.rmdir(`${tmp}/empty`)
    await box.fs.rmdir(tmp, { recursive: true })
    await expect(box.fs.access(tmp)).rejects.toMatchObject({ code: 'not-found' })
  })
})

// A fixed runtime clock: 2023-11-14T22:13:20Z.
const now = 1_700_000_000_000
const clock = { monotonic: () => 5, wall: () => now }

describe('metadata', () => {
  test('stamps the runtime clock and stores modes, owners, times and links', async () => {
    await using box = await Runtime.create({
      clock,
      files: { '/work/secret/key': 'k' },
      tools: [fs()],
    })
    await box.fs.writeFile('a', 'hi')
    const fresh = { atimeMs: now, birthtimeMs: now, ctimeMs: now, gid: 0, mtimeMs: now, uid: 0 }
    expect(await box.fs.stat('a')).toStrictEqual({
      ...fresh,
      mode: 0o100644,
      nlink: 1,
      size: 2,
      type: 'file',
    })
    await box.fs.chmod('a', 0o755)
    await box.fs.chown('a', 1000, 100)
    // Node reads a number as seconds and a date as milliseconds.
    await box.fs.utimes('a', 1, new Date(1_234_567_890_123))
    expect(await box.fs.stat('a')).toStrictEqual({
      ...fresh,
      atimeMs: 1000,
      gid: 100,
      mode: 0o100755,
      mtimeMs: 1_234_567_890_123,
      nlink: 1,
      size: 2,
      type: 'file',
      uid: 1000,
    })
    // A read follows the link and lstat describes the link itself.
    await box.fs.symlink('a', 'l')
    expect(await box.fs.readFile('l', 'utf8')).toBe('hi')
    expect((await box.fs.stat('l')).mode).toBe(0o100755)
    expect(await box.fs.lstat('l')).toStrictEqual({
      ...fresh,
      mode: 0o120777,
      nlink: 1,
      size: 1,
      type: 'symlink',
    })
    expect(await box.fs.readlink('l')).toBe('a')
    // lutimes sets the link's times and leaves its target's alone.
    await box.fs.lutimes('l', 2, 3)
    expect((await box.fs.lstat('l')).mtimeMs).toBe(3000)
    expect((await box.fs.stat('l')).mtimeMs).toBe(1_234_567_890_123)
    await expect(box.fs.readlink('a')).rejects.toThrow(new Runtime.HostError('invalid-path'))
    await box.fs.symlink('y', 'x')
    await box.fs.symlink('/work/x', 'y')
    await expect(box.fs.readFile('x')).rejects.toThrow(new Runtime.HostError('loop'))
    // Both names share the bytes, and a write through either stamps the clock again.
    await box.fs.link('a', 'b')
    await box.fs.appendFile('b', '!')
    expect(await box.fs.readFile('a', 'utf8')).toBe('hi!')
    const { mtimeMs, nlink } = await box.fs.stat('a')
    expect({ mtimeMs, nlink }).toStrictEqual({ mtimeMs: now, nlink: 2 })
    await box.fs.rm('b')
    expect((await box.fs.stat('a')).nlink).toBe(1)
    await box.fs.mkdir('pub/sub', { recursive: true })
    expect((await box.fs.stat('pub')).nlink).toBe(3)
    await box.fs.symlink('/work/secret/key', 'pub/key')
    await box.fs.symlink('../../etc/passwd', 'pub/etc')
    await box.fs.symlink('sub', 'pub/dir')
    // A link never reaches past the view's grant or the volume's root.
    const view = box.scope({ permissions: { read: ['/work/pub'], write: ['/work/pub'] } })
    await expect(view.fs.readFile('/work/pub/key')).rejects.toThrow(denied)
    await expect(view.fs.writeFile('/work/pub/key', 'x')).rejects.toThrow(denied)
    await expect(view.fs.stat('/work/pub/etc')).rejects.toThrow(denied)
    expect((await view.fs.lstat('/work/pub/key')).type).toBe('symlink')
    await view.fs.writeFile('/work/pub/dir/n', 'N')
    expect(await box.fs.readFile('pub/sub/n', 'utf8')).toBe('N')
    expect(await view.fs.readdir('/work/pub', { withFileTypes: true })).toStrictEqual([
      { name: 'dir', type: 'symlink' },
      { name: 'etc', type: 'symlink' },
      { name: 'key', type: 'symlink' },
      { name: 'sub', type: 'directory' },
    ])
  })

  test('survives a store and keeps guarded edits working', async () => {
    const store = memory()
    {
      await using box = await Runtime.create({
        clock,
        files: { '/work/run.sh': 'echo one\n' },
        store,
        tools: [fs()],
      })
      await box.fs.chmod('run.sh', 0o700)
      await box.fs.utimes('run.sh', new Date(5), new Date(6))
      await box.fs.mkdir('bin')
      await box.fs.chmod('bin', 0o750)
      await box.fs.symlink('../run.sh', 'bin/run')
      await box.fs.link('run.sh', 'bin/hard')
      await box.fs.chown('bin/hard', 7, 8)
    }
    await using next = await Runtime.restore({ clock, store, tools: [fs()] })
    expect(await next.fs.stat('bin/run')).toStrictEqual({
      atimeMs: 5,
      birthtimeMs: now,
      ctimeMs: now,
      gid: 8,
      mode: 0o100700,
      mtimeMs: 6,
      nlink: 2,
      size: 9,
      type: 'file',
      uid: 7,
    })
    expect((await next.fs.stat('bin')).mode).toBe(0o040750)
    expect((await next.fs.lstat('bin/run')).mode).toBe(0o120777)
    expect(await next.fs.readlink('bin/run')).toBe('../run.sh')
    // An observation through the link names the target, which a guarded edit then changes.
    const { file } = await next.fs.readText('bin/run')
    expect(file.path).toBe('/work/run.sh')
    expect(await next.fs.edit(file, { oldText: 'one', newText: 'two' })).toMatchObject({
      status: 'committed',
    })
    expect(await next.fs.readFile('bin/hard', 'utf8')).toBe('echo two\n')
    expect((await next.fs.stat('run.sh')).mtimeMs).toBe(now)
  })

  test('shows Node fs in a cell the same metadata and stamps the cell clock', async () => {
    await using box = await Runtime.create({
      clock,
      files: { '/work/a': 'hi' },
      tools: [fs(), javascript({ lib: ['node'] })],
    })
    await box.fs.chmod('a', 0o755)
    await box.fs.symlink('a', 'l')
    await box.fs.link('a', 'b')
    const run = await box.js.exec(`
      const fs = require('node:fs')
      const s = fs.statSync('l')
      const l = fs.lstatSync('l')
      fs.symlinkSync('b', 'm')
      fs.chmodSync('b', 0o600)
      fs.utimesSync('a', 1, 2)
      fs.lutimesSync('m', 3, 4)
      fs.chownSync('a', 5, 6)
      fs.writeFileSync('c', 'x')
      fs.linkSync('c', 'd')
      fs.symlinkSync('p', 'q')
      fs.symlinkSync('q', 'p')
      const loop = (() => { try { fs.readFileSync('p') } catch (e) { return e.code } })()
      text(JSON.stringify([s.mode, s.nlink, s.mtimeMs, s.isSymbolicLink(), l.mode,
        l.isSymbolicLink(), fs.readlinkSync('l'), fs.readFileSync('m', 'utf8'), loop,
        fs.statSync('d').nlink, fs.readdirSync('.', { withFileTypes: true })
          .filter(e => e.isSymbolicLink()).map(e => e.name)]))
    `)
    expect(run.output).toStrictEqual([
      {
        text: JSON.stringify([
          0o100755,
          2,
          now,
          false,
          0o120777,
          true,
          'a',
          'hi',
          'ELOOP',
          2,
          ['l', 'm', 'p', 'q'],
        ]),
        type: 'text',
      },
    ])
    // The host reads what the cell changed.
    expect(await box.fs.readlink('m')).toBe('b')
    expect((await box.fs.lstat('m')).mtimeMs).toBe(4000)
    const { atimeMs, gid, mode, mtimeMs, uid } = await box.fs.stat('b')
    expect({ atimeMs, gid, mode, mtimeMs, uid }).toStrictEqual({
      atimeMs: 1000,
      gid: 6,
      mode: 0o100600,
      mtimeMs: 2000,
      uid: 5,
    })
    expect((await box.fs.stat('d')).nlink).toBe(2)
    // A restored session reads the volume's current metadata, not the adapter's saved copy.
    const session = box.js.session.create()
    await session.exec(`globalThis.node = require('node:fs'); text(node.statSync('l').mode)`)
    const snapshot = session.snapshot()
    session.close()
    await box.fs.chmod('a', 0o700)
    const restored = box.js.session.restore({ snapshot })
    try {
      const again = await restored.exec(
        `text(JSON.stringify([node.statSync('l').mode, node.lstatSync('l').mode]))`,
      )
      expect(again.output).toStrictEqual([{ text: '[33216,41471]', type: 'text' }])
    } finally {
      restored.close()
    }
    // A deterministic cell stamps its own clock, which a replay repeats. The clock never reads
    // earlier than `startedAt`, which is past the runtime clock.
    const cell = box.js.spawn(`require('fs').writeFileSync('e', 'x')`, {
      deterministic: { seed: 1, startedAt: 1_800_000_000_000 },
    })
    cell.close()
    expect((await box.fs.stat('e')).mtimeMs).toBe(1_800_000_000_000)
  })
})

describe('scope', () => {
  test('checks each grant on a hot path and rereads mutable path bytes', async () => {
    await using os = await Runtime.create({
      files: { '/work/a': 'A', '/work/b': 'B' },
      tools: [fs()],
    })
    const a = os.scope({ permissions: { read: ['/work/a'], write: ['/work/a'] } })
    const b = os.scope({ permissions: { read: ['/work/b'], write: ['/work/b'] } })

    await a.fs.appendFile('a', '1')
    await expect(b.fs.appendFile('a', '2')).rejects.toThrow(denied)
    expect((await a.fs.readText('a')).text).toBe('A1')
    await expect(b.fs.readFile('a')).rejects.toThrow(denied)

    const path = new Uint8Array([97])
    expect(await os.fs.readFile(path)).toStrictEqual(new Uint8Array([65, 49]))
    path[0] = 98
    expect(await os.fs.readFile(path)).toStrictEqual(new Uint8Array([66]))
  })

  test('captures policy and seed data before loading either tool', async () => {
    const read = ['/work/src']
    const seed = new Uint8Array([65])
    const opening = Runtime.create({
      cwd: '/work/src',
      files: { '/work/src/x': seed, '/work/src2/x': 'B' },
      permissions: { read, write: ['/work/src'] },
      tools: [fs(), javascript()],
    })
    read[0] = '/work'
    seed[0] = 66
    await using os = await opening
    expect(os.capabilities).toStrictEqual({
      cwd: '/work/src',
      env: [],
      net: [],
      languages: ['js'],
      tools: [],
      limits: { fuel: 100_000_000, memoryBytes: 64 << 20 },
      permissions: { read: ['/work/src'], write: ['/work/src'] },
    })
    const view = os.scope({ permissions: { read: ['/work/src/x'] }, tools: ['fs'] })
    const { file, text } = await view.fs.readText('x')
    expect(text).toBe('A')
    expect(file.path).toBe('/work/src/x')
    for (const path of ['/work/src2/x', '../src/x', '/work/src/../../etc/hosts', '/workbench/x'])
      await expect(os.fs.readFile(path)).rejects.toThrow(denied)
    await expect(view.fs.edit(file, { oldText: 'A', newText: 'Z' })).rejects.toThrow(denied)
    await expect(view.js.exec('text(1)')).rejects.toThrow(denied)
    expect(() => view.scope({ permissions: { read: ['/work/src'] } })).toThrow(denied)
    const js = os.scope({ tools: ['js'] })
    expect(() => js.scope({ tools: ['fs'] })).toThrow(denied)
    await expect(js.fs.readFile('x')).rejects.toThrow(denied)
    expect(await js.js.exec('text(typeof globalThis.fs)')).toStrictEqual({
      logs: [],
      output: [{ text: 'undefined', type: 'text' }],
      status: 'ok',
      stored: {},
    })
  })

  test('rejects invalid seeds, missing parents and malformed paths', async () => {
    await expect(Runtime.create({ files: { '/tmp/bad': 'x' }, tools: [fs()] })).rejects.toThrow(
      denied,
    )
    await expect(
      Runtime.create({ files: { '/work/a': 'a', '/work/a/b': 'b' }, tools: [fs()] }),
    ).rejects.toThrow(new Runtime.HostError('invalid-path'))
    await using os = await Runtime.create({ tools: [fs()] })
    expect('js' in os).toBe(false)
    for (const path of ['', 'a\0b', 'x//y', 'x/./y'])
      await expect(os.fs.writeText(path, 'x')).rejects.toThrow(
        new Runtime.HostError('invalid-path'),
      )
    // A private name may hold a backslash, as a POSIX file name may.
    await os.fs.writeText('x\\y', 'x')
    expect((await os.fs.readText('x\\y')).text).toBe('x')
    await expect(os.fs.appendFile('missing/log', 'x')).rejects.toThrow(
      new Runtime.HostError('not-found'),
    )
    expect(() => os.scope({ permissions: { read: ['/work\0/tmp'] } })).toThrow(
      new Runtime.HostError('invalid-path'),
    )
  })

  test('rejects malformed text, sizes, options and roots before the volume changes', async () => {
    await using os = await Runtime.create({ files: { '/work/a': 'A' }, tools: [fs()] })
    const code = (value: Runtime.HostError['code']) => new Runtime.HostError(value)
    await expect(os.fs.writeText('b', '\uD800')).rejects.toThrow(code('invalid-text'))
    await expect(os.fs.writeFile('b', 'x'.repeat((16 << 20) + 1))).rejects.toThrow(code('limit'))
    await expect(os.fs.writeFile('b', new Uint8Array((16 << 20) + 1))).rejects.toThrow(
      code('limit'),
    )
    await expect(os.fs.writeFile('x'.repeat(4097), 'x')).rejects.toThrow(code('limit'))
    // @ts-expect-error Untyped callers can request an unknown mode.
    await expect(os.fs.writeFile('b', 'x', { mode: 'merge' })).rejects.toThrow(code('unsupported'))
    await expect(os.fs.truncate('a', -1)).rejects.toThrow(code('invalid-range'))
    const { file } = await os.fs.readText('a')
    const edit = { newText: 'B', oldText: 'A' }
    // @ts-expect-error An observation already names its path.
    await expect(os.fs.edit(file, { ...edit, path: 'a' })).rejects.toThrow(code('unsupported'))
    // @ts-expect-error The switch takes a boolean.
    await expect(os.fs.edit(file, { ...edit, replaceAll: 1 })).rejects.toThrow(code('unsupported'))
    // A volatile volume keeps no receipts, so it refuses a retry stream.
    const request = { sequence: 1, stream: 's' }
    await expect(os.fs.edit(file, { ...edit, request })).rejects.toThrow(code('unsupported'))
    // @ts-expect-error Roots are a list.
    expect(() => os.scope({ permissions: { read: '/work' } })).toThrow(code('unsupported'))
    // Each root is valid, but 1,000 roots of 11 bytes join to more than 8,192 bytes.
    const many = Array.from({ length: 1000 }, (_, i) => `/work/${String(i).padStart(5, '0')}`)
    expect(() => os.scope({ permissions: { read: many } })).toThrow(code('limit'))
    expect(
      os.scope({ permissions: { read: many.slice(0, 600) } }).capabilities.permissions,
    ).toStrictEqual({
      read: many.slice(0, 600),
      write: [],
    })
    expect(await os.fs.readdir('.')).toStrictEqual(['a'])
    expect(await os.fs.readFile('a', 'utf8')).toBe('A')
    // Bytes cross raw, so a write of exactly 16 MiB lands whole, with its first and last byte.
    const full = new Uint8Array(16 << 20).fill(0xff)
    full[0] = 0
    await os.fs.writeFile('full', full)
    const read = await os.fs.readFile('full')
    expect(read.length).toBe(16 << 20)
    expect(read[0]).toBe(0)
    expect(read[(16 << 20) - 1]).toBe(0xff)
  })
})

describe('cp', () => {
  test('refuses replacement without force and lists entries with their types', async () => {
    await using os = await Runtime.create({
      files: { '/work/a': 'A', '/work/b': 'B', '/work/d/e': 'E' },
      tools: [fs()],
    })
    await expect(os.fs.copyFile('a', 'b', { exclusive: true })).rejects.toThrow(
      new Runtime.HostError('exists'),
    )
    await os.fs.copyFile('a', 'c', { exclusive: true })
    // Without force, cp refuses to replace a destination, as in the Rust and Zig hosts.
    await expect(os.fs.cp('a', 'b', { force: false })).rejects.toThrow(
      new Runtime.HostError('exists'),
    )
    await os.fs.cp('d', 'f', { recursive: true })
    await os.fs.rm('missing', { force: true })
    await expect(os.fs.rm('missing')).rejects.toThrow(new Runtime.HostError('not-found'))
    expect(await os.fs.glob('*.none')).toStrictEqual([])
    expect(await os.fs.readdir('.', { withFileTypes: true })).toStrictEqual([
      { name: 'a', type: 'file' },
      { name: 'b', type: 'file' },
      { name: 'c', type: 'file' },
      { name: 'd', type: 'directory' },
      { name: 'f', type: 'directory' },
    ])
    expect(await os.fs.readdir('f', { withFileTypes: true })).toStrictEqual([
      { name: 'e', type: 'file' },
    ])
    const texts = await Promise.all(['b', 'c', 'f/e'].map((path) => os.fs.readFile(path, 'utf8')))
    expect(texts).toStrictEqual(['B', 'A', 'E'])
  })
})

describe('edit', () => {
  test('keeps byte and line offsets across a front deletion, regrowth and append', async () => {
    const path = 'doc'
    const first = 'a'.repeat(4095) + '\n'
    const second = 'b'.repeat(4095) + '\n'
    const tail = 'tail\n'.repeat(40000)
    await using os = await Runtime.create({
      files: { '/work/doc': first + second + tail },
      tools: [fs()],
    })

    const line = await os.fs.readText(path, { startLine: 2, lineCount: 1 })
    const edit = { newText: '', oldText: second }
    expect((await os.fs.edit(line.file, edit)).status).toBe('committed')
    expect(await os.fs.edit(line.file, edit)).toStrictEqual({ status: 'conflict' })
    const next = await os.fs.readText(path, { startLine: 2, lineCount: 1 })
    expect(next.file.startByte).toBe(4096)
    expect(next.text).toBe('tail\n')

    const added = '猫\n'.repeat(1024)
    const grow = await os.fs.edit(next.file, { newText: added + 'tail', oldText: 'tail' })
    expect(grow.status).toBe('committed')
    await os.fs.appendFile(path, 'end')
    const end = await os.fs.readText(path, { startLine: 41026 })
    expect(end.file.startByte).toBe(208192)
    expect(end.text).toBe('end')
    expect((await os.fs.readText(path)).text).toBe(first + added + tail + 'end')
  })

  test('preserves cross-page UTF-8, CRLF, and untouched suffix pages through growth and shrink', async () => {
    const head = '\ufeff' + 'a'.repeat(4090) + '\r\n'
    const tail = 't\n'.repeat(6000) + 'end'
    const path = 'doc'
    await using os = await Runtime.create({
      files: { '/work/doc': head + '猫\r\n' + tail },
      tools: [fs()],
    })
    const line = await os.fs.readText(path, { startLine: 2, lineCount: 1 })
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
    expect((await os.fs.edit(line.file, { oldText: '猫', newText: grown })).status).toBe(
      'committed',
    )
    expect((await os.fs.readText(path, { startLine: 6004 })).text).toBe('end')
    const next = await os.fs.readText(path, { startLine: 2, lineCount: 2 })
    expect(next.text).toBe(grown + '\r\n')
    expect((await os.fs.edit(next.file, { oldText: grown, newText: '' })).status).toBe('committed')
    expect((await os.fs.readText(path)).text).toBe(head + '\r\n' + tail)
    expect((await os.fs.readText(path, { startLine: 6003 })).text).toBe('end')
    expect((await os.fs.readText(path, { startLine: 6004 })).lineCount).toBe(0)
  })

  test('replaces only exact matches after a long shared prefix', async () => {
    // Both suffixes have fingerprint 68336635 in base 16777619 modulo 2^32.
    const prefix = 'a'.repeat(7333)
    const oldText = prefix + '1220lnd'
    const keep = 'a'.repeat(131072) + '12i6ueu'
    await using os = await Runtime.create({
      files: { '/work/log': `${keep}:${oldText}:${oldText}` },
      tools: [fs()],
    })
    const { file } = await os.fs.readText('log')
    if (!file.whole) throw Error('Expected the whole file.')
    const result = await os.fs.edit(file, { newText: '雪', oldText, replaceAll: true })
    expect(result.status).toBe('committed')
    expect((await os.fs.readText('log')).text).toBe(`${keep}:雪:雪`)
  })

  test('checks machine identity, freshness, range and coverage before changing bytes', async () => {
    const path = 'a'
    await using os = await Runtime.create({ files: { '/work/a': 'aaa\naaa' }, tools: [fs()] })
    await using other = await Runtime.create({ files: { '/work/a': 'aaa\naaa' }, tools: [fs()] })
    const { file } = await os.fs.readText(path)
    if (!file.whole) throw Error('Expected the whole file.')
    const edit = { newText: 'bb', oldText: 'aa' }
    expect(await other.fs.edit(file, edit)).toStrictEqual({ status: 'conflict' })
    expect(await os.fs.edit(file, edit)).toStrictEqual({ status: 'ambiguous' })
    expect(await os.fs.edit(file, { ...edit, oldText: 'z' })).toStrictEqual({ status: 'no-match' })
    const partial = await os.fs.readText(path, { lineCount: 1 })
    const forged = { ...partial.file, whole: true as const }
    await expect(os.fs.writeText(forged, 'lost')).rejects.toThrow(
      new Runtime.HostError('invalid-range'),
    )
    await expect(os.fs.edit(forged, { ...edit, replaceAll: true })).rejects.toThrow(
      new Runtime.HostError('invalid-range'),
    )
    await expect(os.fs.edit(file, { ...edit, oldText: '' })).rejects.toThrow(
      new Runtime.HostError('invalid-text'),
    )
    expect((await os.fs.edit(file, { ...edit, replaceAll: true })).status).toBe('committed')
    const after = await os.fs.readText(path)
    expect(after.text).toBe('bba\nbba')
    expect((await os.fs.writeText('b', 'peer')).status).toBe('committed')
    const result = await os.fs.edit(after.file, { newText: 'y', oldText: 'bba\n' })
    expect(result.status).toBe('committed')
    expect(await os.fs.readFile(path, 'utf8')).toBe('ybba')
    expect(await os.fs.writeText(path, 'x')).toStrictEqual({ status: 'conflict' })
  })

  test('an absolute observation survives a change of directory, but not a racing edit', async () => {
    await using os = await Runtime.create({
      files: { '/work/a/log': 'A', '/work/b/log': 'B' },
      tools: [fs()],
    })
    const a = os.scope({ cwd: '/work/a' })
    const b = os.scope({ cwd: '/work/b' })
    const { file } = await a.fs.readText('log')
    const results = await Promise.all(
      ['Y', 'Z'].map((newText) => b.fs.edit(file, { oldText: 'A', newText })),
    )
    expect(results.map((r) => r.status)).toStrictEqual(['committed', 'conflict'])
    expect((await a.fs.readText('log')).text).toBe('Y')
    expect((await b.fs.readText('log')).text).toBe('B')
    await os.close()
    await expect(a.fs.readFile('log')).rejects.toThrow(new Runtime.HostError('closed'))
  })
})

describe('readFile', () => {
  test('returns owned binary ranges, checks text separately and handles split code points', async () => {
    await using os = await Runtime.create({ tools: [fs()] })
    // Paths cross the core as UTF-8 text, so a byte path names valid UTF-8.
    const path = new Uint8Array([0xc3, 0xa9])
    const data = new Uint8Array([0, 255, 254])
    expect(await os.fs.writeFile(path, data, { mode: 'create' })).toStrictEqual({
      paths: [new Uint8Array([47, 119, 111, 114, 107, 47, 0xc3, 0xa9])],
      status: 'committed',
      version: expect.any(String),
    })
    expect(await os.fs.writeFile(path, '', { mode: 'create' })).toStrictEqual({
      status: 'conflict',
    })
    const copy = await os.fs.readFile(path, { range: { offset: 1n, length: 9 } })
    expect(copy).toStrictEqual(new Uint8Array([255, 254]))
    expect(await os.fs.readFile(path, { range: { offset: 2n ** 54n, length: 1 } })).toStrictEqual(
      new Uint8Array(),
    )
    await os.fs.writeFile(path, '', { mode: 'replace' })
    expect(copy).toStrictEqual(new Uint8Array([255, 254]))
    expect(await os.fs.readFile(path)).toStrictEqual(new Uint8Array())
    await os.fs.appendFile('x', new Uint8Array([0xc3]))
    await expect(os.fs.readText('x')).rejects.toThrow(new Runtime.HostError('invalid-text'))
    const appended = await os.fs.appendFile('x', new Uint8Array([0xa9]))
    const { file, text } = await os.fs.readText('x')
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
    await os.fs.writeFile('x', invalid, { mode: 'replace' })
    await expect(os.fs.readText('x', { lineCount: 1 })).rejects.toThrow(
      new Runtime.HostError('invalid-text'),
    )
    await expect(os.fs.readText('x', { startLine: 0 })).rejects.toThrow(
      new Runtime.HostError('invalid-range'),
    )
    await expect(os.fs.readFile(path, { range: { offset: -1n, length: 2 } })).rejects.toThrow(
      new Runtime.HostError('invalid-range'),
    )
  })

  test('leaves the old observation valid when a write exceeds the file limit', async () => {
    await using os = await Runtime.create({ tools: [fs()] })
    const path = 'limit'
    await os.fs.appendFile(path, 'a\n'.repeat(8 << 20))
    const last = await os.fs.readText(path, { startLine: 8 << 20, lineCount: 1 })
    expect(last.text).toBe('a\n')
    await expect(os.fs.appendFile(path, 'b')).rejects.toThrow(new Runtime.HostError('limit'))
    await expect(os.fs.edit(last.file, { oldText: 'a', newText: 'bb' })).rejects.toThrow(
      new Runtime.HostError('limit'),
    )
    expect((await os.fs.edit(last.file, { oldText: 'a', newText: 'c' })).status).toBe('committed')
    expect(await os.fs.readFile(path, { range: { offset: 16777213n, length: 8 } })).toStrictEqual(
      new Uint8Array([10, 99, 10]),
    )
  })
})

describe('writeFile', () => {
  test('copies a sliced input across disjoint pages without calling the owner', async () => {
    await using os = await Runtime.create({
      files: { '/work/log': 'old', '/work/peer': 'keep' },
      tools: [fs()],
    })
    const path = 'log'
    const { file } = await os.fs.readText(path)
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
    await expect(readOnly.fs.writeFile(path, data, { mode: 'replace' })).rejects.toThrow(denied)
    expect((await os.fs.readText(path)).file).toStrictEqual(file)

    const pending = os.fs.writeFile(path, data, { mode: 'replace' })
    bytes.fill(0)
    const result = await pending
    if (result.status !== 'committed') throw Error('Unexpected conflict.')
    expect((await os.fs.readText(path, { startLine: 2, lineCount: 1 })).text).toBe('b\n')
    expect((await os.fs.readText(path)).text).toBe(expected)
    expect((await os.fs.readText('peer')).text).toBe('keep')
    expect(await os.fs.edit(file, { oldText: 'old', newText: 'lost' })).toStrictEqual({
      status: 'conflict',
    })

    result.paths[0]!.fill(0)
    const next = await os.fs.appendFile(path, '')
    expect(next.paths).toStrictEqual([new TextEncoder().encode('/work/log')])
  })
})

// An in-memory backend whose next call can throw one code.
function tree(seed: Record<string, string>) {
  const entries = new Map<string, Uint8Array | 'directory'>(
    Object.entries(seed).map(([path, text]) => [path, new TextEncoder().encode(text)]),
  )
  const state = { entries, failNext: '' }
  const fail = (code: string) => Object.assign(new Error(code), { code })
  const check = () => {
    const code = state.failNext
    state.failNext = ''
    if (code) throw fail(code)
  }
  const parent = (path: string) => path.slice(0, path.lastIndexOf('/')) || '/'
  const backend: Files.Backend = {
    list: (path) =>
      [...entries]
        .filter(([key]) => parent(key) === path)
        .map(([key, value]) => ({
          name: key.slice(key.lastIndexOf('/') + 1),
          type: value === 'directory' ? 'directory' : 'file',
        })),
    mkdir: (path) => void entries.set(path, 'directory'),
    read(path) {
      const value = entries.get(path)
      if (value === undefined) throw fail('ENOENT')
      if (value === 'directory') throw fail('EISDIR')
      return value
    },
    remove: (path) => void entries.delete(path),
    rename(path, target) {
      const value = entries.get(path)
      if (value === undefined) throw fail('ENOENT')
      entries.delete(path)
      entries.set(target, value)
    },
    stat(path) {
      check()
      if (path === '/') return { size: 0, type: 'directory' }
      const value = entries.get(path)
      if (value === undefined) throw fail('ENOENT')
      return value === 'directory'
        ? { size: 0, type: 'directory' }
        : { size: value.length, type: 'file' }
    },
    write: (path, data) => void entries.set(path, data),
  }
  return Object.assign(state, { backend })
}
