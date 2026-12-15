/**
 * Drives real JavaScript and TypeScript modules through the public wasm host.
 * @module
 */
import * as Sync from 'node:fs'
import * as Fs from 'node:fs/promises'
import * as Host from 'node:os'
import {
  type Cell,
  type CellEvent,
  type FileRequest,
  type Json,
  Sandbox,
  type JavaScriptPolicy,
  type Session,
} from 'zembed'
import { javascript, tool } from 'zembed/tools'

// Each case owns its realm, even when several cases share an image and host policy.
async function turn(
  os: Sandbox.Sandbox,
  input: { source: string } & Parameters<Session['exec']>[1] &
    Parameters<Sandbox.Sandbox['js']['session']['create']>[0],
) {
  const { limits, sandbox, source, stored, ...options } = input
  const session = os.js.session.create({
    ...(limits && { limits }),
    ...(sandbox && { sandbox }),
    ...(stored && { stored }),
  })
  try {
    return await session.exec(source, options)
  } finally {
    session.close()
  }
}

function resume(cell: Cell) {
  for (let i = 0; i < 1000 && cell.state.status === 'paused'; i++) cell.proceed()
  return cell.state
}

describe('create', () => {
  test('inherits, restricts and restores independent grants on the same machine', async () => {
    const search = () => 'found'
    const tools = { search }
    const env: Record<string, string> = { NODE_ENV: 'test', SECRET: 'hidden' }
    await using os = await Sandbox.create({
      env,
      tools: [
        javascript({
          lib: ['web', 'node', 'web'],
          limits: { memoryBytes: 16 << 20, maxChecks: 4 },
        }),
        tool({ name: 'catalog', actions: tools }),
      ],
    })
    tools.search = () => 'changed'
    env.NODE_ENV = 'changed'
    const source = `text([await sandbox.catalog.search().catch(() => null),process.env.NODE_ENV ?? null])`
    for (const useTools of [true, false]) {
      const result = await turn(os, { source, ...(useTools ? {} : { tools: ['js'] }) })
      expect(result).toStrictEqual({
        output: [{ type: 'text', text: JSON.stringify([useTools ? 'found' : null, 'test']) }],
        stored: {},
        status: 'ok',
      })
    }
    // A scope keeps only the named variables. It cannot add one the owner lacks.
    const read = 'text([process.env.NODE_ENV ?? null, process.env.SECRET ?? null])'
    expect(os.capabilities.env).toStrictEqual(['NODE_ENV', 'SECRET'])
    const narrow = os.scope({ permissions: { env: ['NODE_ENV'] } })
    expect(narrow.capabilities.env).toStrictEqual(['NODE_ENV'])
    expect((await narrow.js.exec(read)).output).toStrictEqual([
      { type: 'text', text: '["test",null]' },
    ])
    expect((await os.js.exec(read)).output).toStrictEqual([
      { type: 'text', text: '["test","hidden"]' },
    ])
    expect(() => narrow.scope({ permissions: { env: ['SECRET'] } })).toThrow('denied')
    expect(() => os.scope({ permissions: { env: ['HOME'] } })).toThrow('denied')
    await expect(Sandbox.create({ env: { 'A=B': 'x' } })).rejects.toThrow('unsupported')
    // @ts-expect-error Untyped callers cannot install callbacks or use a stale allowlist.
    await expect(turn(os, { source, programs: [] })).rejects.toThrow('policy')
    // @ts-expect-error Even registered callbacks cannot replace the list of names.
    await expect(turn(os, { source, tools })).rejects.toThrow('policy')
    for (const options of [
      { limits: { maxChecks: 0 } },
      { limits: { maxChecks: 5 } },
      { limits: { memoryBytes: (1 << 20) - 1 } },
      { limits: { memoryBytes: 17 << 20 } },
    ])
      await expect(turn(os, { source, ...options })).rejects.toThrow('policy')
    expect(
      (await turn(os, { source, tools: ['js', 'catalog'], limits: { maxChecks: 3 } })).output,
    ).toStrictEqual([{ type: 'text', text: '["found","test"]' }])
  })

  test('restricts image exchanges to the granted provider', async () => {
    const exchange = (request: string) => (request === 'read' ? 'result' : undefined)
    await using os = await Sandbox.create({
      tools: [javascript({ lib: ['web'], sandbox: { exchange } })],
    })
    const source = `for (const request of ['read', 'write']) {
      try { text(__zembedHost('exchange', request)) } catch { text('denied') }
    }`
    expect((await turn(os, { source })).output).toStrictEqual([
      { text: 'result', type: 'text' },
      { text: 'denied', type: 'text' },
    ])
    expect((await turn(os, { sandbox: {}, source })).output).toStrictEqual([
      { text: 'denied', type: 'text' },
      { text: 'denied', type: 'text' },
    ])
    await expect(turn(os, { sandbox: { exchange: () => 'other' }, source })).rejects.toThrow(
      'policy',
    )
  })

  test('keeps journal adapters across a pending call without replaying earlier draws', async () => {
    const numbers = [41, 42]
    const clock = { wall: () => numbers.shift()!, monotonic: () => 9 }
    const random = {
      number: () => 0.125,
      bytes: (length: number) => new Uint8Array(length).fill(17),
    }
    await using os = await Sandbox.create({ clock, random, tools: [javascript({ lib: ['web'] })] })
    const cell = os.js.spawn(
      `const n=Date.now(); await tools.checkpoint(); text([n,+new Date(),performance.now(),Math.random(),crypto.getRandomValues(new Uint8Array(2)).toHex()])`,
      { sandbox: {} },
    )
    const snapshot = cell.snapshot()
    cell.close()
    const restored = os.js.restore({ snapshot })
    try {
      expect(restored.state.events).toStrictEqual([])
      expect(restored.resolve({ id: 1, value: null })).toStrictEqual({
        // The monotonic source reads 9 at start, which becomes the time origin.
        events: [{ type: 'text', text: '[41,42,0,0.125,"1111"]' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      restored.close()
    }
  })

  test('confines real workspace mutations and checks both rename endpoints', async () => {
    const root = await Fs.mkdtemp(`${Host.tmpdir()}/zembed-workspace-`)
    try {
      const provider = (request: FileRequest): Json => {
        const file = (name: string) => root + name.slice('/work'.length)
        if (request.op === 'rename') Sync.renameSync(file(request.from), file(request.to))
        else {
          const name = file(request.path)
          if (request.op === 'read') {
            if (!Sync.existsSync(name)) return { kind: 'none' }
            if (Sync.statSync(name).isDirectory()) return { kind: 'dir' }
            return { kind: 'file', data: Sync.readFileSync(name, 'base64') }
          }
          if (request.op === 'write') Sync.writeFileSync(name, request.data, 'base64')
          if (request.op === 'remove') Sync.unlinkSync(name)
        }
        return {}
      }
      const fs = { provider, read: ['/work'], write: ['/work'] }
      await using os = await Sandbox.create({
        tools: [javascript({ lib: ['node'], sandbox: { fs } })],
      })
      const source = `const fs=require('fs'); fs.writeFileSync('a','one'); fs.renameSync('a','b'); text(fs.readFileSync('b','utf8'))`
      expect(await turn(os, { source })).toStrictEqual({
        output: [{ type: 'text', text: 'one' }],
        status: 'ok',
        stored: {},
      })
      expect(await Fs.readFile(root + '/b', 'utf8')).toBe('one')
      const narrow = { fs: { ...fs, read: ['/work/b'], write: [] } }
      const opened = os.js.spawn(`const fs = require('fs')
          const fd = fs.openSync('b','r+')
          await tools.checkpoint()
          try { fs.writeSync(fd,'two') } catch { text('revoked') }`)
      const snapshot = opened.snapshot()
      opened.close()
      const resumed = os.js.restore({ snapshot, sandbox: narrow })
      try {
        expect(resumed.resolve({ id: 1, value: null })).toStrictEqual({
          events: [{ type: 'text', text: 'revoked' }],
          status: 'ok',
          pending: [],
        })
      } finally {
        resumed.close()
      }
      const check = await turn(os, {
        sandbox: narrow,
        source: `const fs = require('fs')
          text(fs.readFileSync('b','utf8'))
          try { fs.readFileSync('bad') } catch { text('no read') }
          try { fs.writeFileSync('b','two') } catch { text('no write') }`,
      })
      expect(check).toStrictEqual({
        output: ['one', 'no read', 'no write'].map((text) => ({ type: 'text', text })),
        status: 'ok',
        stored: {},
      })
      expect(await Fs.readFile(root + '/b', 'utf8')).toBe('one')
      const restricted = { fs: { ...fs, write: ['/work/b'] } }
      expect(
        (await turn(os, { sandbox: restricted, source: `require('fs').renameSync('b','bad')` }))
          .status,
      ).toBe('failed')
      expect(await Fs.readdir(root)).toStrictEqual(['b'])
      for (const grant of [
        { ...fs, read: ['/work2'] },
        { ...fs, write: ['/work/../bad'] },
        { ...fs, provider: () => null },
      ])
        await expect(turn(os, { source, sandbox: { fs: grant } })).rejects.toThrow('policy')
      expect((await turn(os, { source: `require('fs').unlinkSync('b')` })).status).toBe('ok')
      expect(await Fs.readdir(root)).toStrictEqual([])
    } finally {
      await Fs.rm(root, { recursive: true, force: true })
    }
  })

  test('adds Intl and Temporal only to the libraries that name them', async () => {
    // Expected values follow ECMA-402 and the Temporal proposal for the UTC epoch.
    const source = `const date = new Intl.DateTimeFormat('en-US', { timeZone: 'UTC', dateStyle: 'long' })
      text([date.format(0), new Intl.NumberFormat('de-DE').format(1234.5),
        Temporal.PlainDate.from('2026-12-31').add({ days: 1 }).toString(),
        typeof require === 'function' ? require('node:path').join('a', 'b') : typeof fetch].join('|'))`
    const cases = [
      [['node', 'esnext.intl'], 'a/b'],
      [['esnext.temporal', 'web'], 'function'],
      [['esnext.intl'], 'undefined'],
    ] as const
    for (const [lib, tail] of cases) {
      await using box = await Sandbox.create({ tools: [javascript({ lib })] })
      // The image parses English date patterns once. Parsing them per cell takes over 10M.
      expect(await box.js.exec(source, { limits: { fuel: 1_000_000 } })).toStrictEqual({
        output: [{ type: 'text', text: `January 1, 1970|1.234,5|2027-01-01|${tail}` }],
        status: 'ok',
        stored: {},
      })
    }
    await using plain = await Sandbox.create({ tools: [javascript({ lib: ['node'] })] })
    expect((await plain.js.exec('text(typeof Intl + typeof Temporal)')).output).toStrictEqual([
      { type: 'text', text: 'undefinedundefined' },
    ])
  })

  test('rejects unavailable libraries, ambiguous images and unsupported permissions', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-cell-web.wasm', import.meta.url))
    const image = await WebAssembly.compile(bytes)
    const random = { number: () => 1, bytes: () => new Uint8Array(0) }
    await using os = await Sandbox.create({
      permissions: { net: ['other.example.org'] },
      random,
      tools: [javascript({ image, lib: ['esnext', 'web'] })],
    })
    await expect(
      Sandbox.create({ tools: [javascript({ limits: { memoryBytes: 0 } })] }),
    ).rejects.toThrow('policy')
    await expect(
      Sandbox.create({ tools: [javascript({ limits: { memoryBytes: 2 ** 32 } })] }),
    ).rejects.toThrow('policy')
    await expect(
      Sandbox.create({ tools: [javascript({ limits: { maxChecks: -1 } })] }),
    ).rejects.toThrow('policy')
    // An out-of-range number reads as 0. A short byte reply throws in the guest.
    const bad = await turn(os, {
      source: `text(Math.random())
        try { crypto.getRandomValues(new Uint8Array(1)) } catch { text('invalid bytes') }`,
    })
    expect(bad.output).toStrictEqual([
      { type: 'text', text: '0' },
      { type: 'text', text: 'invalid bytes' },
    ])
    const source = `text(await fetch('https://example.org').then(()=>true,()=>false))`
    expect((await turn(os, { source })).output).toStrictEqual([{ type: 'text', text: 'false' }])
    // A net-only scope narrows hosts and keeps file roots. It cannot add a host.
    expect(os.capabilities.net).toStrictEqual(['other.example.org'])
    const offline = os.scope({ permissions: { net: [] } })
    expect(offline.capabilities.net).toStrictEqual([])
    expect(offline.capabilities.permissions).toStrictEqual(os.capabilities.permissions)
    expect(() => os.scope({ permissions: { net: ['example.org'] } })).toThrow('denied')
    await expect(Sandbox.create({ permissions: { net: ['Bad Host'] } })).rejects.toThrow(
      'unsupported',
    )
    await expect(Sandbox.create({ tools: [javascript({ image, module: image })] })).rejects.toThrow(
      'policy',
    )
    await expect(Sandbox.create({ tools: [javascript({ image, lib: ['node'] })] })).rejects.toThrow(
      'mismatch',
    )
    await expect(
      Sandbox.create({ tools: [javascript({ image, lib: ['web', 'esnext.intl'] })] }),
    ).rejects.toThrow('mismatch')
    await expect(
      Sandbox.create({ tools: [javascript({ image, sandbox: { fs: { provider: () => null } } })] }),
    ).rejects.toThrow('compatible')
    await expect(
      Sandbox.create({ tools: [javascript({ lib: ['bogus' as 'web'] })] }),
    ).rejects.toThrow('Unknown library')
    await expect(
      Sandbox.create({ tools: [javascript({ sandbox: { tools: {} } as JavaScriptPolicy })] }),
    ).rejects.toThrow('policy')
    await expect(
      // @ts-expect-error Reject legacy tools on untyped calls.
      turn(os, { source: '', tools: { __zembedFetch: () => null } }),
    ).rejects.toThrow('policy')
  })

  test('selects the syntax and keeps cells independent on one supplied module', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-cell-ts.wasm', import.meta.url))
    await using sandbox = await Sandbox.create({
      tools: [javascript({ module: await WebAssembly.compile(bytes) })],
    })
    const cell = sandbox.js.spawn(`const n:number=await tools.get(); text(n)`, { language: 'ts' })
    try {
      expect(await turn(sandbox, { source: `text(load('x'))`, stored: { x: 9 } })).toStrictEqual({
        output: [{ type: 'text', text: '9' }],
        status: 'ok',
        stored: {},
      })
      expect(cell.resolve({ id: 1, value: 42 })).toStrictEqual({
        events: [{ type: 'text', text: '42' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      cell.close()
    }
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => sandbox.js.restore({ snapshot: new Uint8Array(10) })).toThrow('snapshot')
  })
})

describe('spawn', () => {
  test('leaves nested JavaScript for the manual caller to settle', async () => {
    await using owner = await Sandbox.create()
    const source = `text(await sandbox.js.exec('text(42)', { tools: ['js'] }))`
    const cell = owner.js.spawn(source)
    try {
      const input = { source: 'text(42)', tools: ['js'] }
      expect(cell.state.pending).toStrictEqual([{ id: 1, input, name: 'js.exec', type: 'tool' }])
      expect(cell.resolve({ id: 1, value: 21 })).toStrictEqual({
        events: [{ text: '21', type: 'text' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      cell.close()
    }
  })

  test('distinguishes missing inputs from null without treating tools as a promise', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const single = sandbox.js.spawn('await sandbox.jobs.run(); await tools.t(null)')
    const only = { type: 'tool', input: null, name: 'jobs.run', id: 1, omitted: true }
    expect(single.state.pending).toStrictEqual([only])
    const snapshot = single.snapshot()
    single.close()
    const restored = sandbox.js.restore({ snapshot })
    try {
      expect(restored.state.pending).toStrictEqual([only])
      expect(restored.resolve({ id: 1, value: 0 }).pending).toStrictEqual([
        { type: 'tool', input: null, name: 't', id: 2 },
      ])
    } finally {
      restored.close()
    }
    const cell = sandbox.js.spawn(
      `await tools; await Promise.all([tools.t(null), tools.t(), tools.t(undefined)])`,
    )
    try {
      const call = { type: 'tool', input: null, name: 't' }
      const pending = [
        { ...call, id: 1 },
        { ...call, id: 2, omitted: true },
        { ...call, id: 3, omitted: true },
      ]
      expect(cell.state).toStrictEqual({ events: pending, pending, status: 'waiting' })
    } finally {
      cell.close()
    }
  })

  test('orders effects and removes a timer without settling a tool', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript({ typescript: false })] })
    const cell = sandbox.js.spawn(`
      text('before')
      const timer=setTimeout(()=>text('late'),20)
      store('x',1)
      const promise=tools.read({x:load('x')})
      clearTimeout(timer)
      image('data:image/png;base64,QQ==','low')
      yield_control()
      yield_control()
      text(await promise.catch(e=>e.message))
    `)
    try {
      const call = { type: 'tool', id: 2, name: 'read', input: { x: 1 } }
      expect(cell.state).toStrictEqual({
        events: [
          { type: 'text', text: 'before' },
          { type: 'timer', id: 1, delayMs: 20 },
          { type: 'store', key: 'x', value: 1 },
          call,
          { type: 'timer-cleared', id: 1 },
          { type: 'image', dataUrl: 'data:image/png;base64,QQ==', detail: 'low' },
          { type: 'yield' },
          { type: 'yield' },
        ],
        pending: [call],
        status: 'waiting',
      })
      expect(() => cell.resolve({ id: 1, value: null })).toThrow('pending')
      expect(() => cell.proceed()).toThrow('paused')
      expect(cell.reject({ id: 2, message: 'missing' })).toStrictEqual({
        events: [{ type: 'text', text: 'missing' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      cell.close()
    }
    expect(() => sandbox.js.spawn('', { language: 'ts' })).toThrow('TypeScript')
    expect(() => sandbox.js.spawn('', { limits: { memoryBytes: 2 ** 32 } })).toThrow('limit')
  })
})

describe('restore', () => {
  test('requires fresh workspace authorization and respects a tighter fuel ceiling', async () => {
    const sandbox = {
      fs: { read: ['/work/x'], provider: () => ({ kind: 'file', data: 'b2s=' }) },
    }
    await using first = await Sandbox.create({ tools: [javascript({ lib: ['node'], sandbox })] })
    const cell = first.js.spawn(`await tools.stop();
        try { text(require('fs').readFileSync('x','utf8')) } catch { text('denied') }
        for(let i=0;i<100000;i++) {}`)
    const snapshot = cell.snapshot().slice()
    cell.close()
    await using fresh = await Sandbox.create({ tools: [javascript({ lib: ['node'], sandbox })] })
    const sliced = fresh.js.restore({ snapshot, limits: { slice: 1000 } })
    try {
      expect(sliced.resolve({ id: 1, value: null }).status).toBe('paused')
    } finally {
      sliced.close()
    }
    for (const grant of [{}, { sandbox }, { sandbox, limits: { maxChecks: 1 } }]) {
      const restored = fresh.js.restore({ snapshot, ...grant })
      try {
        const result = restored.resolve({ id: 1, value: null })
        if (grant.limits) expect(result).toMatchObject({ limit: 'fuel', status: 'limited' })
        else {
          expect(result.status).toBe('ok')
          expect(result.events).toStrictEqual([
            { type: 'text', text: grant.sandbox ? 'ok' : 'denied' },
          ])
        }
      } finally {
        restored.close()
      }
    }
  })

  test('recovers pending calls without repeating effects', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const cell = sandbox.js.spawn(`store('x',7);text(await tools.a(load('x')))`)
    const snapshot = cell.snapshot()
    cell.close()
    const restored = sandbox.js.restore({ snapshot })
    try {
      expect(restored.state).toStrictEqual({
        events: [],
        pending: [{ type: 'tool', id: 1, input: 7, name: 'a' }],
        status: 'waiting',
      })
      expect(restored.resolve({ id: 1, value: 8 })).toStrictEqual({
        events: [{ type: 'text', text: '8' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      restored.close()
    }
  })

  test('recovers an older call when a paused thaw reaches its next wait', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const cell = sandbox.js.spawn(
      `
      const p=tools.slow()
      await tools.fast()
      for(let i=0;i<1000;i++){}
      text(await p)
    `,
      { limits: { slice: 1000 } },
    )
    resume(cell)
    expect(cell.resolve({ id: 2, value: null }).status).toBe('paused')
    const snapshot = cell.snapshot()
    cell.close()
    const restored = sandbox.js.restore({ snapshot })
    try {
      expect(restored.state).toStrictEqual({ events: [], pending: [], status: 'paused' })
      expect(resume(restored)).toStrictEqual({
        events: [],
        pending: [{ type: 'tool', id: 1, name: 'slow', input: null, omitted: true }],
        status: 'waiting',
      })
      restored.resolve({ id: 1, value: 'ok' })
      expect(resume(restored)).toStrictEqual({
        events: [{ type: 'text', text: 'ok' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      restored.close()
    }
  })
})

describe('exec', () => {
  test('keeps host exception details out of the guest', async () => {
    await using sandbox = await Sandbox.create({
      tools: [
        tool({
          name: 'storage',
          actions: {
            read: () => {
              throw new Error('private host detail')
            },
          },
        }),
      ],
    })
    expect(
      await turn(sandbox, {
        source: `try {await sandbox.storage.read()} catch(e){text(e.message)}`,
      }),
    ).toStrictEqual({ output: [{ text: 'Tool failed', type: 'text' }], status: 'ok', stored: {} })
  })

  test('refuses an oversized batch before dispatch', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    expect(
      await turn(sandbox, {
        source: `
      const requests=[]
      for(let n=0;n<257;n++) requests.push(tools.read(n))
      await Promise.all(requests)
    `,
      }),
    ).toStrictEqual({ status: 'limited', limit: 'operations', output: [], stored: {} })
  })

  test('overlaps tools, fires a timer and carries writes across waits', async () => {
    const gate = Promise.withResolvers<number>()
    await using sandbox = await Sandbox.create({
      tools: [
        javascript({ typescript: true }),
        tool({
          name: 'gate',
          actions: {
            first: () => gate.promise,
            second: (input, context) => {
              gate.resolve(context.id + 1)
              return input
            },
          },
        }),
      ],
    })
    const events: string[] = []
    expect(
      await turn(sandbox, {
        language: 'ts',
        onEvent: (event) => events.push(event.type),
        source: `
      const values:number[]=await Promise.all([sandbox.gate.first(),sandbox.gate.second(load('x'))])
      await new Promise(resolve=>setTimeout(resolve,1))
      store('values',values)
      text(values)
      try {await tools.toString()} catch(e){text(e.message)}
    `,
        stored: { x: 2 },
      }),
    ).toStrictEqual({
      output: [
        { type: 'text', text: '[3,2]' },
        { type: 'text', text: 'Unknown tool: toString' },
      ],
      status: 'ok',
      stored: { values: [3, 2] },
    })
    expect(events).toStrictEqual(['tool', 'tool', 'timer', 'store', 'text', 'tool', 'text'])
  })

  test('returns diagnostics for a stalled promise and a depleted budget', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    expect(await turn(sandbox, { source: 'await new Promise(()=>{})' })).toStrictEqual({
      error: { message: 'The cell waits without a pending call.' },
      output: [],
      status: 'failed',
      stored: {},
    })
    expect(await turn(sandbox, { limits: { maxChecks: 1 }, source: 'for(;;){}' })).toStrictEqual({
      status: 'limited',
      limit: 'fuel',
      output: [],
      stored: {},
    })
  })

  test('lets the host cancel a CPU-bound guest without a tool call', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const controller = new AbortController()
    const result = turn(sandbox, {
      signal: controller.signal,
      source: 'for(;;){}',
      limits: { maxChecks: 1_000 },
    })
    controller.abort('stop')
    await expect(result).resolves.toStrictEqual({ status: 'cancelled', output: [], stored: {} })
  })

  test('aborts a tool that never answers and preserves the reason', async () => {
    const controller = new AbortController()
    const started = Promise.withResolvers<AbortSignal>()
    await using sandbox = await Sandbox.create({
      tools: [
        tool({
          name: 'gate',
          actions: {
            hold: (_input, context) => {
              started.resolve(context.signal)
              return new Promise<null>(() => {})
            },
          },
        }),
      ],
    })
    const result = turn(sandbox, { signal: controller.signal, source: 'await sandbox.gate.hold()' })
    const signal = await started.promise
    controller.abort('stop')
    await expect(result).resolves.toStrictEqual({ status: 'cancelled', output: [], stored: {} })
    expect(signal.reason).toBe('stop')
  })
})

describe('sessions', () => {
  test('narrows nested tools for one turn without replay on restore', async () => {
    let calls = 0
    const rates = tool({ actions: { base: () => ++calls }, name: 'rates' })
    const market = tool({
      actions: { price: (_, context) => context.sandbox.rates!.base!() },
      name: 'market',
    })
    await using sandbox = await Sandbox.create({ tools: [market, rates] })
    const session = sandbox.js.session.create()
    const source = `text(await sandbox.market.price().catch(e => e.message))`
    const snapshot = (() => {
      try {
        const cell = session.spawn(source)
        expect(cell.state.status).toBe('waiting')
        return cell.snapshot()
      } finally {
        session.close()
      }
    })()
    const restored = sandbox.js.session.restore({ snapshot })
    try {
      expect(restored.current?.state.events).toStrictEqual([])
      await expect(restored.exec(source)).rejects.toThrow('busy')
      expect(restored.current?.resolve({ id: 1, value: 42 })).toStrictEqual({
        events: [{ text: '42', type: 'text' }],
        pending: [],
        status: 'ok',
      })
      expect(calls).toBe(0)
      await expect(restored.exec(source, { tools: ['missing'] })).rejects.toThrow('denied')
      await expect(restored.exec(source, { tools: ['market'] })).rejects.toThrow('denied')
      const cases = [
        { tools: ['js', 'market'], text: 'Tool failed' },
        { tools: ['js', 'rates'], text: 'Unknown tool: market.price' },
        { tools: ['js', 'market', 'rates'], text: '1' },
        { text: '2' },
      ]
      for (const entry of cases) {
        const { text, ...options } = entry
        expect(await restored.exec(source, { ...options })).toStrictEqual({
          output: [{ text, type: 'text' }],
          status: 'ok',
          stored: {},
        })
      }
      expect(calls).toBe(2)
    } finally {
      restored.close()
    }
  })

  test('delivers effects before tools and detaches each registration independently', async () => {
    const log: string[] = []
    await using sandbox = await Sandbox.create({
      tools: [
        tool({
          name: 'market',
          actions: {
            price(input: number) {
              log.push('dispatch')
              return input
            },
          },
        }),
      ],
    })
    const session = sandbox.js.session.create()
    const first = (event: CellEvent) => log.push(`first:${event.type}`)
    const second = (event: CellEvent) => {
      log.push(`second:${event.type}`)
      session.off('event', second)
      session.on('event', (next) => log.push(`late:${next.type}`))
    }
    const stop = session.on('event', first)
    const stopText = session.on('text', (event) => log.push(`text:${event.text}`))
    session.addEventListener('event', first)
    session.addEventListener('event', second)
    session.addEventListener('tool', (event) => log.push(`tool:${event.name}`))
    try {
      expect(
        await session.exec('text(await sandbox.market.price(42))', {
          onEvent: (event) => log.push(`turn:${event.type}`),
        }),
      ).toStrictEqual({ output: [{ text: '42', type: 'text' }], status: 'ok', stored: {} })
      session.removeEventListener('event', first)
      const detach = session.addEventListener('event', first)
      stop()
      await session.exec('store("x", 1)')
      detach()
      detach()
      stopText()
      await session.exec('text(2)')
      const restored = sandbox.js.session.restore({ snapshot: session.snapshot() })
      try {
        await restored.exec('text(1)')
      } finally {
        restored.close()
      }
      expect(log).toStrictEqual([
        'first:tool',
        'second:tool',
        'tool:market.price',
        'turn:tool',
        'dispatch',
        'first:text',
        'text:42',
        'late:text',
        'turn:text',
        'late:store',
        'first:store',
        'late:text',
      ])
    } finally {
      session.close()
    }
    session.removeEventListener('event', second)
    expect(() => session.on('text', first)).toThrow('closed')
  })

  test('keeps a closure and storage across languages, waits and idle checkpoints', async () => {
    await using sandbox = await Sandbox.create({
      tools: [
        javascript({ typescript: true }),
        tool({ actions: { add: (n: number) => n + 1 }, name: 'math' }),
      ],
    })
    const session = sandbox.js.session.create({ allTools: ['math.add'], stored: { seed: 40 } })
    const events: string[] = []
    const snapshot = (() => {
      try {
        const setup = session.spawn(`let n: number = load('seed'); globalThis.next = () => ++n`, {
          language: 'ts',
        })
        expect(setup.state).toStrictEqual({ events: [], pending: [], status: 'ok' })
        setup.close()
        expect(session.current).toBeUndefined()
        return session.snapshot()
      } finally {
        session.close()
      }
    })()
    const restored = sandbox.js.session.restore({ snapshot })
    try {
      expect(restored.current).toBeUndefined()
      expect(
        await restored.exec(`store('x', await tools[ALL_TOOLS[0]](next())); text(load('x'))`, {
          onEvent(event) {
            events.push(event.type)
            expect(() => restored.spawn('')).toThrow('busy')
            expect(() => restored.close()).toThrow('busy')
          },
        }),
      ).toStrictEqual({ output: [{ text: '42', type: 'text' }], status: 'ok', stored: { x: 42 } })
      expect(events).toStrictEqual(['tool', 'store', 'text'])
      expect(await restored.exec(`text([next(),load('x'),String(next)])`)).toStrictEqual({
        output: [{ text: '[42,42,"() => ++n"]', type: 'text' }],
        status: 'ok',
        stored: {},
      })
    } finally {
      restored.close()
    }
  })

  test('restores outstanding work without replay and retires old handles', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const session = sandbox.js.session.create()
    // A dropped promise still owns work that must finish before the next turn.
    const source = `tools.ask('a').then(value => text(value))`
    const cell = session.spawn(source)
    expect(session.current).toBe(cell)
    expect(() => session.spawn(source)).toThrow('busy')
    await expect(session.exec(source)).rejects.toThrow('busy')
    const snapshot = cell.snapshot()
    cell.close()
    expect(() => session.spawn(source)).toThrow('closed')
    session.close()
    expect(() => sandbox.js.restore({ snapshot })).toThrow('snapshot')
    const restored = sandbox.js.session.restore({ snapshot })
    try {
      const turn = restored.current!
      expect(turn.state).toStrictEqual({
        events: [],
        pending: [{ id: 1, input: 'a', name: 'ask', type: 'tool' }],
        status: 'waiting',
      })
      expect(turn.resolve({ id: 1, value: 7 })).toStrictEqual({
        events: [{ type: 'text', text: '7' }],
        pending: [],
        status: 'ok',
      })
      expect(restored.current).toBeUndefined()
      const next = restored.spawn(source)
      const id = next.state.pending[0]!.id
      expect(() => turn.resolve({ id, value: 8 })).toThrow('closed')
      expect(() => turn.snapshot()).toThrow('closed')
      turn.close()
      expect(next.resolve({ id, value: 9 })).toStrictEqual({
        events: [{ type: 'text', text: '9' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      restored.close()
    }
  })

  test('resumes a paused turn and invalidates it on session close', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const session = sandbox.js.session.create()
    const source = 'for(let i=0;i<10000;i++){} text(5)'
    const cell = session.spawn(source, { limits: { slice: 500 } })
    const snapshot = session.snapshot()
    session.close()
    expect(() => cell.proceed()).toThrow('closed')
    const restored = sandbox.js.session.restore({ snapshot })
    try {
      expect(restored.current?.state.status).toBe('paused')
      expect(resume(restored.current!)).toStrictEqual({
        events: [{ type: 'text', text: '5' }],
        pending: [],
        status: 'ok',
      })
      expect(restored.current).toBeUndefined()
    } finally {
      restored.close()
    }
  })

  test('recovers from syntax and guest errors but requires restore after exhaustion', async () => {
    await using sandbox = await Sandbox.create({ tools: [javascript()] })
    const session = sandbox.js.session.create()
    const source = 'text(globalThis.x)'
    try {
      await session.exec('globalThis.x = 3')
      for (const bad of ['const =', 'throw new Error("bad")']) {
        expect((await session.exec(bad)).status).toBe('failed')
        expect(await session.exec(source)).toStrictEqual({
          output: [{ text: '3', type: 'text' }],
          status: 'ok',
          stored: {},
        })
      }
      const snapshot = session.snapshot()
      expect(await session.exec('for(;;){}', { limits: { maxChecks: 1 } })).toStrictEqual({
        status: 'limited',
        limit: 'fuel',
        output: [],
        stored: {},
      })
      expect(() => session.snapshot()).toThrow()
      expect(() => session.spawn(source)).toThrow()
      const restored = sandbox.js.session.restore({ snapshot })
      try {
        expect(await restored.exec(source)).toStrictEqual({
          output: [{ text: '3', type: 'text' }],
          status: 'ok',
          stored: {},
        })
      } finally {
        restored.close()
      }
    } finally {
      session.close()
    }
  })

  test('requires a checkpoint after cancellation during a tool wait', async () => {
    const controller = new AbortController()
    await using sandbox = await Sandbox.create({
      tools: [
        tool({
          name: 'gate',
          actions: {
            hold() {
              controller.abort('stop')
              return null
            },
          },
        }),
      ],
    })
    const session = sandbox.js.session.create({ limits: { slice: 500 } })
    try {
      const source = 'await sandbox.gate.hold()'
      for (const slice of [0, 501])
        expect(() => session.spawn(source, { limits: { slice } })).toThrow('policy')
      const result = session.exec(source, { signal: controller.signal })
      await expect(result).resolves.toStrictEqual({ status: 'cancelled', output: [], stored: {} })
      expect(() => session.spawn(source)).toThrow('closed')
    } finally {
      session.close()
    }
  })

  test('caps resources and tools and blocks reentry through a synchronous provider', async () => {
    const source = 'text(Date.now())'
    const wall = () => {
      expect(() => sandbox.js.spawn('')).toThrow('busy')
      expect(() => session.close()).toThrow('busy')
      return 77
    }
    await using sandbox = await Sandbox.create({
      clock: { monotonic: () => 1, wall },
      tools: [javascript({ lib: ['web'], limits: { maxChecks: 100 } })],
    })
    expect(() => sandbox.js.session.create({ limits: { maxChecks: 101 } })).toThrow('policy')
    const session = sandbox.js.session.create({ limits: { maxChecks: 50 } })
    try {
      const limits = { memoryBytes: 1 << 20, maxChecks: 30 }
      expect(() => session.spawn(source, { limits })).toThrow('policy')
      expect(() => session.spawn(source, { limits: { maxChecks: 51 } })).toThrow('policy')
      // @ts-expect-error A turn cannot register handlers.
      await expect(session.exec(source, { tools: { add: () => 1 } })).rejects.toThrow('policy')
      expect(await session.exec(source)).toStrictEqual({
        output: [{ text: '77', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      const snapshot = session.snapshot()
      expect(() => sandbox.js.session.restore({ snapshot, limits: { maxChecks: 0 } })).toThrow(
        'policy',
      )
    } finally {
      session.close()
    }
  })
})

describe('zembed:cell', () => {
  test('attaches immutable context to one cell or session and hides it from children', async () => {
    await using sandbox = await Sandbox.create()
    const read = `import * as cell from 'zembed:cell'
      text([cell.context.root, Object.isFrozen(cell.context.tags), Object.keys(cell)])`
    const cell = sandbox.js.spawn(read, { context: { root: '/', tags: ['a'] } })
    expect(cell.state.events).toStrictEqual([
      { text: '["/",true,["context","emit","bytes"]]', type: 'text' },
    ])
    cell.close()

    const session = sandbox.js.session.create({ context: { n: 21 } })
    try {
      // Turns share one realm, so a second static import would redeclare the binding.
      await session.exec(`globalThis.first = (await import('zembed:cell')).context`)
      const turn = await session.exec(`import * as cell from 'zembed:cell'
        const child = await sandbox.js.exec(
          "import * as cell from 'zembed:cell'; text(String(cell.context))")
        text([cell.context === first, cell.context.n * 2, child.output[0].text])`)
      expect(turn.output).toStrictEqual([{ text: '[true,42,"undefined"]', type: 'text' }])
    } finally {
      session.close()
    }

    // The serialized context may fill 1 MiB, quotes included, and no more.
    const length = `import * as cell from 'zembed:cell'; text(cell.context.length)`
    const full = sandbox.js.spawn(length, { context: 'x'.repeat((1 << 20) - 2) })
    expect(full.state.events).toStrictEqual([{ text: String((1 << 20) - 2), type: 'text' }])
    full.close()
    expect(() => sandbox.js.spawn(length, { context: 'x'.repeat((1 << 20) - 1) })).toThrow(
      expect.objectContaining({ code: 'invalid-limit' }),
    )
    // @ts-expect-error A function is not JSON.
    expect(() => sandbox.js.spawn(length, { context: () => 1 })).toThrow(
      expect.objectContaining({ code: 'invalid-json' }),
    )
  })

  test('passes context to a guest child and forwards its messages in order', async () => {
    await using sandbox = await Sandbox.create()
    const session = sandbox.js.session.create()
    const seen: string[] = []
    session.on('message', (event) => seen.push(`${event.name}:${JSON.stringify(event.data)}`))
    try {
      const turn = await session.exec(`import * as cell from 'zembed:cell'
        cell.emit('before')
        const child = await sandbox.js.exec(
          "import * as cell from 'zembed:cell'; cell.emit('child', cell.context); text('c')",
          { context: { k: [1] } })
        cell.emit('after', child.output[0].text)`)
      expect(turn.output).toStrictEqual([])
      expect(seen).toStrictEqual(['before:null', 'child:{"k":[1]}', 'after:"c"'])
    } finally {
      session.close()
    }
  })

  test('delivers ordered messages as events and keeps them out of the result', async () => {
    await using sandbox = await Sandbox.create()
    const session = sandbox.js.session.create()
    const seen: string[] = []
    session.on('message', (event) => seen.push(`${event.name}:${JSON.stringify(event.data)}`))
    try {
      const turn = await session.exec(
        `import * as cell from 'zembed:cell'
        cell.emit('start')
        text('between')
        await new Promise((resolve) => setTimeout(resolve, 1))
        cell.emit('progress', { done: [1, 2] })`,
        { onEvent: (event) => seen.push(event.type) },
      )
      expect(turn).toStrictEqual({
        output: [{ text: 'between', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      expect(seen).toStrictEqual([
        'start:null',
        'message',
        'text',
        'timer',
        'progress:{"done":[1,2]}',
        'message',
      ])
    } finally {
      session.close()
    }
    // A fresh run delivers messages only to its hook, and validates inputs before it starts.
    const events: string[] = []
    const fresh = await sandbox.js.exec(
      `import * as cell from 'zembed:cell'; cell.emit('done', cell.context); text('ok')`,
      { context: [1], onEvent: (event) => events.push(event.type) },
    )
    expect(fresh.output).toStrictEqual([{ text: 'ok', type: 'text' }])
    expect(events).toStrictEqual(['message', 'text'])
    await expect(
      sandbox.js.exec('text(1)', { context: 'x'.repeat(1 << 20) }),
    ).rejects.toMatchObject({ code: 'invalid-limit' })
    // @ts-expect-error The hook must be a function.
    await expect(sandbox.js.exec('text(1)', { onEvent: 1 })).rejects.toThrow('unsupported')
  })

  test('hands each byte handle to one cell once', async () => {
    await using sandbox = await Sandbox.create()
    const take = `import * as cell from 'zembed:cell'
      const first = await tools.wait().then(() => cell.bytes.take('input'))
      let again
      try { cell.bytes.take('input') } catch (error) { again = error.message }
      text([Array.from(first), again])`
    const owner = sandbox.js.spawn(take, { bytes: { input: new Uint8Array([4, 2]) } })
    // Another cell holds its own handles, so the owner's input is out of its reach.
    const other = sandbox.js.spawn(take)
    other.resolve({ id: 1, value: null })
    expect(other.state.status).toBe('failed')
    expect(other.state.error?.message).toContain(`No bytes named "input"`)
    other.close()
    owner.resolve({ id: 1, value: null })
    expect(owner.state.events).toStrictEqual([
      {
        text: '[[4,2],"No bytes named \\"input\\". Each handle can be taken once."]',
        type: 'text',
      },
    ])
    owner.close()

    // A child started from the session cannot take the session's handle.
    const session = sandbox.js.session.create({ bytes: { input: new Uint8Array([9]) } })
    try {
      const turn = await session.exec(`import * as cell from 'zembed:cell'
        const child = await sandbox.js.exec(
          "import * as cell from 'zembed:cell'; cell.bytes.take('input')")
        text([child.status, Array.from(cell.bytes.take('input'))])`)
      expect(turn.output).toStrictEqual([{ text: '["failed",[9]]', type: 'text' }])
    } finally {
      session.close()
    }

    // Names and bytes together may fill 8 MiB, and a cell takes at most 256 handles.
    const size = `import * as cell from 'zembed:cell'; text(cell.bytes.take('x').length)`
    const full = sandbox.js.spawn(size, { bytes: { x: new Uint8Array((8 << 20) - 1) } })
    expect(full.state.events).toStrictEqual([{ text: String((8 << 20) - 1), type: 'text' }])
    full.close()
    expect(() => sandbox.js.spawn(size, { bytes: { x: new Uint8Array(8 << 20) } })).toThrow(
      expect.objectContaining({ code: 'invalid-limit' }),
    )
    const many = Object.fromEntries(Array.from({ length: 257 }, (_, i) => [i, new Uint8Array()]))
    expect(() => sandbox.js.spawn(size, { bytes: many })).toThrow(
      expect.objectContaining({ code: 'invalid-limit' }),
    )
    // @ts-expect-error Handles hold bytes, not numbers.
    expect(() => sandbox.js.spawn(size, { bytes: { x: [1] } })).toThrow(
      expect.objectContaining({ code: 'invalid-policy' }),
    )
  })
})
