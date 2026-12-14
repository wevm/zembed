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
  Os,
  type Permissions,
  type Session,
} from 'zembed'
import { javascript } from 'zembed/programs'

// Each case owns its realm, even when several cases share an image and host policy.
async function turn(
  os: Os.Os,
  input: Parameters<Session['exec']>[0] & Parameters<Os.Os['js']['session']['create']>[0],
) {
  const { limits, permissions, stored, ...options } = input
  const session = os.js.session.create({
    ...(limits && { limits }),
    ...(permissions && { permissions }),
    ...(stored && { stored }),
  })
  try {
    return await session.exec(options)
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
    const env = ['NODE_ENV']
    await using os = await Os.create({
      permissions: { env },
      programs: [
        javascript({
          lib: ['web', 'node', 'web'],
          tools,
          limits: { memoryBytes: 16 << 20, maxChecks: 4 },
        }),
      ],
    })
    tools.search = () => 'changed'
    env.length = 0
    const source = `text([await tools.search().catch(() => null),process.env.NODE_ENV ?? null])`
    for (const useTools of [true, false])
      for (const useEnv of [true, false]) {
        const result = await turn(os, {
          source,
          ...(useTools ? {} : { tools: {} }),
          ...(useEnv ? {} : { permissions: {} }),
        })
        expect(result).toStrictEqual({
          output: [
            {
              type: 'text',
              text: JSON.stringify([useTools ? 'found' : null, useEnv ? 'test' : null]),
            },
          ],
          stored: {},
          status: 'done',
        })
      }
    for (const options of [
      { tools },
      { tools: { extra: search } },
      { permissions: { env: ['HOME'] } },
      { permissions: { net: ['example.org'] } },
      { limits: { maxChecks: 0 } },
      { limits: { maxChecks: 5 } },
      { limits: { memoryBytes: (1 << 20) - 1 } },
      { limits: { memoryBytes: 17 << 20 } },
    ])
      await expect(turn(os, { source, ...options })).rejects.toThrow('policy')
    expect(
      (await turn(os, { source, tools: { search }, limits: { maxChecks: 3 } })).output,
    ).toStrictEqual([{ type: 'text', text: '["found","test"]' }])
  })

  test('restricts image exchanges to the granted provider', async () => {
    const exchange = (request: string) => (request === 'read' ? 'result' : undefined)
    await using denied = await Os.create({
      programs: [javascript({ lib: ['web'] })],
      providers: { exchange },
    })
    await using os = await Os.create({
      permissions: { exchange: true },
      programs: [javascript({ lib: ['web'] })],
      providers: { exchange },
    })
    const source = `for (const request of ['read', 'write']) {
      try { text(__zembedHost('exchange', request)) } catch { text('denied') }
    }`
    await expect(turn(denied, { permissions: { exchange: true }, source })).rejects.toThrow(
      'policy',
    )
    expect((await turn(denied, { source })).output).toStrictEqual([
      { text: 'denied', type: 'text' },
      { text: 'denied', type: 'text' },
    ])
    expect((await turn(os, { source })).output).toStrictEqual([
      { text: 'result', type: 'text' },
      { text: 'denied', type: 'text' },
    ])
    expect((await turn(os, { permissions: {}, source })).output).toStrictEqual([
      { text: 'denied', type: 'text' },
      { text: 'denied', type: 'text' },
    ])
    // @ts-expect-error Permissions cannot replace the host callback.
    await expect(turn(os, { permissions: { exchange: () => 'other' }, source })).rejects.toThrow(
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
    await using os = await Os.create({
      programs: [javascript({ lib: ['web'] })],
      providers: { clock, random },
    })
    const cell = os.js.spawn({
      permissions: {},
      source: `const n=Date.now(); await tools.checkpoint(); text([n,+new Date(),performance.now(),Math.random(),crypto.getRandomValues(new Uint8Array(2)).toHex()])`,
    })
    const snapshot = cell.snapshot()
    cell.close()
    const restored = os.js.restore({ snapshot })
    try {
      expect(restored.state.events).toStrictEqual([])
      expect(restored.resolve({ id: 1, value: null })).toStrictEqual({
        events: [{ type: 'text', text: '[41,42,9,0.125,"1111"]' }],
        pending: [],
        status: 'done',
      })
    } finally {
      restored.close()
    }
    await expect(
      // @ts-expect-error Only the owner installs time sources.
      turn(os, { source: '', permissions: { clock: { ...clock, wall: () => 0 } } }),
    ).rejects.toThrow('policy')
    await expect(
      // @ts-expect-error Only the owner installs entropy sources.
      turn(os, { source: '', permissions: { random: { ...random, number: () => 0 } } }),
    ).rejects.toThrow('policy')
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
      const fs = { read: ['/work'], write: ['/work'] }
      await using os = await Os.create({
        permissions: { fs },
        programs: [javascript({ lib: ['node'] })],
        providers: { fs: provider },
      })
      const source = `const fs=require('fs'); fs.writeFileSync('a','one'); fs.renameSync('a','b'); text(fs.readFileSync('b','utf8'))`
      expect(await turn(os, { source })).toStrictEqual({
        output: [{ type: 'text', text: 'one' }],
        status: 'done',
        stored: {},
      })
      expect(await Fs.readFile(root + '/b', 'utf8')).toBe('one')
      const narrow = { fs: { ...fs, read: ['/work/b'], write: [] } }
      const opened = os.js.spawn({
        source: `const fs = require('fs')
          const fd = fs.openSync('b','r+')
          await tools.checkpoint()
          try { fs.writeSync(fd,'two') } catch { text('revoked') }`,
      })
      const snapshot = opened.snapshot()
      opened.close()
      const resumed = os.js.restore({ snapshot, permissions: narrow })
      try {
        expect(resumed.resolve({ id: 1, value: null })).toStrictEqual({
          events: [{ type: 'text', text: 'revoked' }],
          status: 'done',
          pending: [],
        })
      } finally {
        resumed.close()
      }
      const check = await turn(os, {
        permissions: narrow,
        source: `const fs = require('fs')
          text(fs.readFileSync('b','utf8'))
          try { fs.readFileSync('bad') } catch { text('no read') }
          try { fs.writeFileSync('b','two') } catch { text('no write') }`,
      })
      expect(check).toStrictEqual({
        output: ['one', 'no read', 'no write'].map((text) => ({ type: 'text', text })),
        status: 'done',
        stored: {},
      })
      expect(await Fs.readFile(root + '/b', 'utf8')).toBe('one')
      const restricted = { fs: { ...fs, write: ['/work/b'] } }
      expect(
        (await turn(os, { permissions: restricted, source: `require('fs').renameSync('b','bad')` }))
          .status,
      ).toBe('failed')
      expect(await Fs.readdir(root)).toStrictEqual(['b'])
      for (const grant of [
        { ...fs, read: ['/work2'] },
        { ...fs, write: ['/work/../bad'] },
        { ...fs, provider: () => null },
      ])
        await expect(turn(os, { source, permissions: { fs: grant } })).rejects.toThrow('policy')
      expect((await turn(os, { source: `require('fs').unlinkSync('b')` })).status).toBe('done')
      expect(await Fs.readdir(root)).toStrictEqual([])
    } finally {
      await Fs.rm(root, { recursive: true, force: true })
    }
  })

  test('rejects unavailable libraries, ambiguous images and unsupported permissions', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-cell-web.wasm', import.meta.url))
    const image = await WebAssembly.compile(bytes)
    const random = { number: () => 1, bytes: () => new Uint8Array(0) }
    await using os = await Os.create({
      permissions: { net: ['other.example.org'] },
      providers: { random },
      programs: [
        javascript({
          image,
          lib: ['esnext', 'web'],
        }),
      ],
    })
    await expect(
      Os.create({ programs: [javascript({ limits: { memoryBytes: 0 } })] }),
    ).rejects.toThrow('policy')
    await expect(
      Os.create({ programs: [javascript({ limits: { memoryBytes: 2 ** 32 } })] }),
    ).rejects.toThrow('policy')
    await expect(
      Os.create({ programs: [javascript({ limits: { maxChecks: -1 } })] }),
    ).rejects.toThrow('policy')
    const bad = await turn(os, {
      permissions: {},
      source: `try { Math.random() } catch { text('invalid number') }
        try { crypto.getRandomValues(new Uint8Array(1)) } catch { text('invalid bytes') }`,
    })
    expect(bad.output).toStrictEqual([
      { type: 'text', text: 'invalid number' },
      { type: 'text', text: 'invalid bytes' },
    ])
    const source = `text(await fetch('https://example.org').then(()=>true,()=>false))`
    expect(
      (await turn(os, { source, permissions: { net: ['other.example.org'] } })).output,
    ).toStrictEqual([{ type: 'text', text: 'false' }])
    await expect(Os.create({ programs: [javascript({ image, module: image })] })).rejects.toThrow(
      'policy',
    )
    await expect(Os.create({ programs: [javascript({ image, lib: ['node'] })] })).rejects.toThrow(
      'mismatch',
    )
    await expect(
      Os.create({ programs: [javascript({ image })], permissions: { env: ['HOME'] } }),
    ).rejects.toThrow('compatible')
    await expect(
      Os.create({ programs: [javascript({ lib: ['bogus' as 'web'] })] }),
    ).rejects.toThrow('Unknown library')
    await expect(Os.create({ permissions: { tools: {} } as Permissions })).rejects.toThrow(
      'unsupported',
    )
    await expect(
      Os.create({ programs: [javascript({ tools: { __zembedFetch: () => null } })] }),
    ).rejects.toThrow('policy')
  })

  test('selects the syntax and keeps cells independent on one supplied module', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-cell-ts.wasm', import.meta.url))
    await using os = await Os.create({
      programs: [javascript({ module: await WebAssembly.compile(bytes) })],
    })
    const cell = os.js.spawn({
      language: 'ts',
      source: `const n:number=await tools.get(); text(n)`,
    })
    try {
      expect(await turn(os, { source: `text(load('x'))`, stored: { x: 9 } })).toStrictEqual({
        output: [{ type: 'text', text: '9' }],
        status: 'done',
        stored: {},
      })
      expect(cell.resolve({ id: 1, value: 42 })).toStrictEqual({
        events: [{ type: 'text', text: '42' }],
        pending: [],
        status: 'done',
      })
    } finally {
      cell.close()
    }
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => os.js.restore({ snapshot: new Uint8Array(10) })).toThrow('snapshot')
  })
})

describe('spawn', () => {
  test('distinguishes missing inputs from null without treating tools as a promise', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const cell = os.js.spawn({
      source: `await tools; await Promise.all([tools.t(null), tools.t(), tools.t(undefined)])`,
    })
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
    await using os = await Os.create({ programs: [javascript()] })
    const cell = os.js.spawn({
      source: `
      text('before')
      const timer=setTimeout(()=>text('late'),20)
      store('x',1)
      const promise=tools.read({x:load('x')})
      clearTimeout(timer)
      image('data:image/png;base64,QQ==','low')
      yield_control()
      yield_control()
      text(await promise.catch(e=>e.message))
    `,
    })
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
        status: 'done',
      })
    } finally {
      cell.close()
    }
    expect(() => os.js.spawn({ language: 'ts', source: '' })).toThrow('TypeScript')
    expect(() => os.js.spawn({ limits: { memoryBytes: 2 ** 32 }, source: '' })).toThrow('limit')
  })
})

describe('restore', () => {
  test('requires fresh workspace authorization and respects a tighter fuel ceiling', async () => {
    const permissions = { fs: { read: ['/work/x'] } }
    const providers = { fs: () => ({ kind: 'file', data: 'b2s=' }) }
    await using first = await Os.create({
      programs: [javascript({ lib: ['node'] })],
      permissions,
      providers,
    })
    const cell = first.js.spawn({
      source: `await tools.stop();
        try { text(require('fs').readFileSync('x','utf8')) } catch { text('denied') }
        for(let i=0;i<100000;i++) {}`,
    })
    const snapshot = cell.snapshot().slice()
    cell.close()
    await using fresh = await Os.create({
      programs: [javascript({ lib: ['node'] })],
      permissions,
      providers,
    })
    const sliced = fresh.js.restore({ snapshot, limits: { slice: 1000 } })
    try {
      expect(sliced.resolve({ id: 1, value: null }).status).toBe('paused')
    } finally {
      sliced.close()
    }
    for (const grant of [{}, { permissions }, { permissions, limits: { maxChecks: 1 } }]) {
      const restored = fresh.js.restore({ snapshot, ...grant })
      try {
        const result = restored.resolve({ id: 1, value: null })
        if (grant.limits) expect(result.status).toBe('failed')
        else {
          expect(result.status).toBe('done')
          expect(result.events).toStrictEqual([
            { type: 'text', text: grant.permissions ? 'ok' : 'denied' },
          ])
        }
      } finally {
        restored.close()
      }
    }
  })

  test('recovers pending calls without repeating effects', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const cell = os.js.spawn({ source: `store('x',7);text(await tools.a(load('x')))` })
    const snapshot = cell.snapshot()
    cell.close()
    const restored = os.js.restore({ snapshot })
    try {
      expect(restored.state).toStrictEqual({
        events: [],
        pending: [{ type: 'tool', id: 1, input: 7, name: 'a' }],
        status: 'waiting',
      })
      expect(restored.resolve({ id: 1, value: 8 })).toStrictEqual({
        events: [{ type: 'text', text: '8' }],
        pending: [],
        status: 'done',
      })
    } finally {
      restored.close()
    }
  })

  test('recovers an older call when a paused thaw reaches its next wait', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const cell = os.js.spawn({
      limits: { slice: 1000 },
      source: `
      const p=tools.slow()
      await tools.fast()
      for(let i=0;i<1000;i++){}
      text(await p)
    `,
    })
    resume(cell)
    expect(cell.resolve({ id: 2, value: null }).status).toBe('paused')
    const snapshot = cell.snapshot()
    cell.close()
    const restored = os.js.restore({ snapshot })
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
        status: 'done',
      })
    } finally {
      restored.close()
    }
  })
})

describe('exec', () => {
  test('keeps host exception details out of the guest', async () => {
    await using os = await Os.create({
      programs: [
        javascript({
          tools: {
            read: () => {
              throw new Error('private host detail')
            },
          },
        }),
      ],
    })
    expect(
      await turn(os, {
        source: `try {await tools.read()} catch(e){text(e.message)}`,
      }),
    ).toStrictEqual({ output: [{ text: 'Tool failed', type: 'text' }], status: 'done', stored: {} })
  })

  test('refuses an oversized batch before dispatch', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    expect(
      await turn(os, {
        source: `
      const requests=[]
      for(let n=0;n<257;n++) requests.push(tools.read(n))
      await Promise.all(requests)
    `,
      }),
    ).toStrictEqual({
      error: { message: 'More than 256 pending calls.' },
      output: [],
      status: 'failed',
      stored: {},
    })
  })

  test('overlaps tools, fires a timer and carries writes across waits', async () => {
    const gate = Promise.withResolvers<number>()
    await using os = await Os.create({
      programs: [
        javascript({
          typescript: true,
          tools: {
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
      await turn(os, {
        language: 'ts',
        onEvent: (event) => events.push(event.type),
        source: `
      const values:number[]=await Promise.all([tools.first(),tools.second(load('x'))])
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
      status: 'done',
      stored: { values: [3, 2] },
    })
    expect(events).toStrictEqual(['tool', 'tool', 'timer', 'store', 'text', 'tool', 'text'])
  })

  test('returns diagnostics for a stalled promise and a depleted budget', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    expect(await turn(os, { source: 'await new Promise(()=>{})' })).toStrictEqual({
      error: { message: 'The cell waits without a pending call.' },
      output: [],
      status: 'failed',
      stored: {},
    })
    expect(await turn(os, { limits: { maxChecks: 1 }, source: 'for(;;){}' })).toStrictEqual({
      error: { message: 'the cell ran past its step budget' },
      output: [],
      status: 'failed',
      stored: {},
    })
  })

  test('lets the host cancel a CPU-bound guest without a tool call', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const controller = new AbortController()
    const result = turn(os, {
      signal: controller.signal,
      source: 'for(;;){}',
      limits: { maxChecks: 1_000 },
    })
    controller.abort('stop')
    await expect(result).rejects.toBe('stop')
  })

  test('aborts a tool that never answers and preserves the reason', async () => {
    const controller = new AbortController()
    const started = Promise.withResolvers<AbortSignal>()
    await using os = await Os.create({
      programs: [
        javascript({
          tools: {
            hold: (_input, context) => {
              started.resolve(context.signal)
              return new Promise<null>(() => {})
            },
          },
        }),
      ],
    })
    const result = turn(os, { signal: controller.signal, source: 'await tools.hold()' })
    const signal = await started.promise
    controller.abort('stop')
    await expect(result).rejects.toBe('stop')
    expect(signal.reason).toBe('stop')
  })
})

describe('sessions', () => {
  test('delivers effects before tools and detaches each registration independently', async () => {
    const log: string[] = []
    await using os = await Os.create({
      programs: [
        javascript({
          tools: {
            echo(input) {
              log.push('dispatch')
              return input
            },
          },
        }),
      ],
    })
    const session = os.js.session.create()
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
        await session.exec({
          onEvent: (event) => log.push(`turn:${event.type}`),
          source: 'text(await tools.echo(42))',
        }),
      ).toStrictEqual({ output: [{ text: '42', type: 'text' }], status: 'done', stored: {} })
      session.removeEventListener('event', first)
      const detach = session.addEventListener('event', first)
      stop()
      await session.exec({ source: 'store("x", 1)' })
      detach()
      detach()
      stopText()
      await session.exec({ source: 'text(2)' })
      const restored = os.js.session.restore({ snapshot: session.snapshot() })
      try {
        await restored.exec({ source: 'text(1)' })
      } finally {
        restored.close()
      }
      expect(log).toStrictEqual([
        'first:tool',
        'second:tool',
        'tool:echo',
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
    await using os = await Os.create({
      programs: [javascript({ typescript: true, tools: { add: (n) => Number(n) + 1 } })],
    })
    const session = os.js.session.create({ allTools: ['add'], stored: { seed: 40 } })
    const events: string[] = []
    const snapshot = (() => {
      try {
        const setup = session.spawn({
          language: 'ts',
          source: `let n: number = load('seed'); globalThis.next = () => ++n`,
        })
        expect(setup.state).toStrictEqual({ events: [], pending: [], status: 'done' })
        setup.close()
        expect(session.current).toBeUndefined()
        return session.snapshot()
      } finally {
        session.close()
      }
    })()
    const restored = os.js.session.restore({ snapshot })
    try {
      expect(restored.current).toBeUndefined()
      expect(
        await restored.exec({
          source: `store('x', await tools[ALL_TOOLS[0]](next())); text(load('x'))`,
          onEvent(event) {
            events.push(event.type)
            expect(() => restored.spawn({ source: '' })).toThrow('busy')
            expect(() => restored.close()).toThrow('busy')
          },
        }),
      ).toStrictEqual({ output: [{ text: '42', type: 'text' }], status: 'done', stored: { x: 42 } })
      expect(events).toStrictEqual(['tool', 'store', 'text'])
      expect(
        await restored.exec({ source: `text([next(),load('x'),String(next)])` }),
      ).toStrictEqual({
        output: [{ text: '[42,42,"() => ++n"]', type: 'text' }],
        status: 'done',
        stored: {},
      })
    } finally {
      restored.close()
    }
  })

  test('restores outstanding work without replay and retires old handles', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const session = os.js.session.create()
    // A dropped promise still owns work that must finish before the next turn.
    const source = `tools.ask('a').then(value => text(value))`
    const cell = session.spawn({ source })
    expect(session.current).toBe(cell)
    expect(() => session.spawn({ source })).toThrow('busy')
    await expect(session.exec({ source })).rejects.toThrow('busy')
    const snapshot = cell.snapshot()
    cell.close()
    expect(() => session.spawn({ source })).toThrow('closed')
    session.close()
    expect(() => os.js.restore({ snapshot })).toThrow('snapshot')
    const restored = os.js.session.restore({ snapshot })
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
        status: 'done',
      })
      expect(restored.current).toBeUndefined()
      const next = restored.spawn({ source })
      const id = next.state.pending[0]!.id
      expect(() => turn.resolve({ id, value: 8 })).toThrow('closed')
      expect(() => turn.snapshot()).toThrow('closed')
      turn.close()
      expect(next.resolve({ id, value: 9 })).toStrictEqual({
        events: [{ type: 'text', text: '9' }],
        pending: [],
        status: 'done',
      })
    } finally {
      restored.close()
    }
  })

  test('resumes a paused turn and invalidates it on session close', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const session = os.js.session.create()
    const source = 'for(let i=0;i<10000;i++){} text(5)'
    const cell = session.spawn({ source, limits: { slice: 500 } })
    const snapshot = session.snapshot()
    session.close()
    expect(() => cell.proceed()).toThrow('closed')
    const restored = os.js.session.restore({ snapshot })
    try {
      expect(restored.current?.state.status).toBe('paused')
      expect(resume(restored.current!)).toStrictEqual({
        events: [{ type: 'text', text: '5' }],
        pending: [],
        status: 'done',
      })
      expect(restored.current).toBeUndefined()
    } finally {
      restored.close()
    }
  })

  test('recovers from syntax and guest errors but requires restore after exhaustion', async () => {
    await using os = await Os.create({ programs: [javascript()] })
    const session = os.js.session.create()
    const source = 'text(globalThis.x)'
    try {
      await session.exec({ source: 'globalThis.x = 3' })
      for (const bad of ['const =', 'throw new Error("bad")']) {
        expect((await session.exec({ source: bad })).status).toBe('failed')
        expect(await session.exec({ source })).toStrictEqual({
          output: [{ text: '3', type: 'text' }],
          status: 'done',
          stored: {},
        })
      }
      const snapshot = session.snapshot()
      expect((await session.exec({ source: 'for(;;){}', limits: { maxChecks: 1 } })).status).toBe(
        'failed',
      )
      expect(() => session.snapshot()).toThrow()
      expect(() => session.spawn({ source })).toThrow()
      const restored = os.js.session.restore({ snapshot })
      try {
        expect(await restored.exec({ source })).toStrictEqual({
          output: [{ text: '3', type: 'text' }],
          status: 'done',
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
    await using os = await Os.create({
      programs: [
        javascript({
          tools: {
            hold() {
              controller.abort('stop')
              return null
            },
          },
        }),
      ],
    })
    const session = os.js.session.create({ limits: { slice: 500 } })
    try {
      const source = 'await tools.hold()'
      for (const slice of [0, 501])
        expect(() => session.spawn({ source, limits: { slice } })).toThrow('policy')
      const result = session.exec({
        signal: controller.signal,
        source,
      })
      await expect(result).rejects.toBe('stop')
      expect(() => session.spawn({ source })).toThrow('closed')
    } finally {
      session.close()
    }
  })

  test('caps resources and tools and blocks reentry through a synchronous provider', async () => {
    const source = 'text(Date.now())'
    const wall = () => {
      expect(() => os.js.spawn({ source: '' })).toThrow('busy')
      expect(() => session.close()).toThrow('busy')
      return 77
    }
    await using os = await Os.create({
      providers: { clock: { monotonic: () => 1, wall } },
      programs: [javascript({ lib: ['web'], limits: { maxChecks: 100 } })],
    })
    expect(() => os.js.session.create({ limits: { maxChecks: 101 } })).toThrow('policy')
    const session = os.js.session.create({ limits: { maxChecks: 50 } })
    try {
      const limits = { memoryBytes: 1 << 20, maxChecks: 30 }
      expect(() => session.spawn({ source, limits })).toThrow('policy')
      expect(() => session.spawn({ source, limits: { maxChecks: 51 } })).toThrow('policy')
      await expect(session.exec({ source, tools: { add: () => 1 } })).rejects.toThrow('policy')
      expect(await session.exec({ source })).toStrictEqual({
        output: [{ text: '77', type: 'text' }],
        status: 'done',
        stored: {},
      })
      const snapshot = session.snapshot()
      expect(() => os.js.session.restore({ snapshot, limits: { maxChecks: 0 } })).toThrow('policy')
    } finally {
      session.close()
    }
  })
})
