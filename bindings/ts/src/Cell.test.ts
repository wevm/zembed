/**
 * Drives real JavaScript and TypeScript modules through the public wasm host.
 * @module
 */
import * as Crypto from 'node:crypto'
import * as Fs from 'node:fs/promises'
import {
  type Answer,
  type Call,
  type Cell,
  type CellEvent,
  type Json,
  Runtime,
  type Session,
} from 'zembed'
import { memory } from 'zembed/stores'
import { javascript, network, python, sh, tool } from 'zembed/tools'

// Each case owns its realm, even when several cases share an image and host policy.
async function turn(
  os: Runtime.Runtime,
  input: { source: string } & Parameters<Session['exec']>[1] &
    Parameters<Runtime.Runtime['js']['session']['create']>[0],
) {
  const { limits, source, stored, ...options } = input
  const session = os.js.session.create({
    ...(limits && { limits }),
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
    await using os = await Runtime.create({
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
    const source = `text([await tools.catalog.search().catch(() => null),process.env.NODE_ENV ?? null])`
    for (const useTools of [true, false]) {
      const result = await turn(os, { source, ...(useTools ? {} : { tools: ['js'] }) })
      expect(result).toStrictEqual({
        logs: [],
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
    await expect(Runtime.create({ env: { 'A=B': 'x' } })).rejects.toThrow('unsupported')
    // @ts-expect-error Untyped callers cannot install callbacks or use a stale allowlist.
    await expect(turn(os, { source, programs: [] })).rejects.toMatchObject({ code: 'invalid-json' })
    // @ts-expect-error Even registered callbacks cannot replace the list of names.
    await expect(turn(os, { source, tools })).rejects.toMatchObject({ code: 'invalid-json' })
    expect(
      (await turn(os, { source, tools: ['js', 'catalog'], limits: { maxChecks: 3 } })).output,
    ).toStrictEqual([{ type: 'text', text: '["found","test"]' }])
  })

  test('keeps journal adapters across a pending call without replaying earlier draws', async () => {
    const numbers = [41, 42]
    const clock = { wall: () => numbers.shift()!, monotonic: () => 9 }
    const random = {
      number: () => 0.125,
      bytes: (length: number) => new Uint8Array(length).fill(17),
    }
    await using os = await Runtime.create({ clock, random, tools: [javascript({ lib: ['web'] })] })
    const cell = os.js.spawn(
      `const n=Date.now(); await tools.checkpoint(); text([n,+new Date(),performance.now(),Math.random(),crypto.getRandomValues(new Uint8Array(2)).toHex()])`,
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

  test('adds Intl and Temporal only to the libraries that name them', async () => {
    // Expected values follow ECMA-402 and the Temporal proposal for the UTC epoch. The Intl
    // module formats English only, so de-DE falls back to the default locale, en-US.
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
      await using box = await Runtime.create({ tools: [javascript({ lib })] })
      // The image parses English date patterns once. Parsing them per cell takes over 10M.
      expect(await box.js.exec(source, { limits: { fuel: 1_000_000 } })).toStrictEqual({
        logs: [],
        output: [{ type: 'text', text: `January 1, 1970|1,234.5|2027-01-01|${tail}` }],
        status: 'ok',
        stored: {},
      })
      // A nested realm shares its parent's frozen image, so even Node with Intl fits it.
      expect(await box.js.exec(`return (await tools.js.exec('2*21')).value`)).toStrictEqual({
        logs: [],
        output: [],
        status: 'ok',
        stored: {},
        value: 42,
      })
    }
    await using plain = await Runtime.create({ tools: [javascript({ lib: ['node'] })] })
    expect((await plain.js.exec('text(typeof Intl + typeof Temporal)')).output).toStrictEqual([
      { type: 'text', text: 'undefinedundefined' },
    ])
  })

  test('rejects unavailable libraries, ambiguous images and unsupported permissions', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-core-web.wasm', import.meta.url))
    const module = await WebAssembly.compile(bytes)
    const random = { number: () => 1, bytes: () => new Uint8Array(0) }
    await using os = await Runtime.create({
      permissions: { net: ['other.example.org'] },
      random,
      tools: [
        javascript({ module, lib: ['esnext', 'web'] }),
        network({ transport: () => Promise.reject(new Error('unreachable')) }),
      ],
    })
    await expect(
      Runtime.create({ tools: [javascript({ limits: { memoryBytes: 0 } })] }),
    ).rejects.toMatchObject({ code: 'unsupported' })
    await expect(
      Runtime.create({ tools: [javascript({ limits: { memoryBytes: 2 ** 32 } })] }),
    ).rejects.toMatchObject({ code: 'unsupported' })
    await expect(
      Runtime.create({ tools: [javascript({ limits: { maxChecks: -1 } })] }),
    ).rejects.toMatchObject({ code: 'unsupported' })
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
    await expect(Runtime.create({ permissions: { net: ['Bad Host'] } })).rejects.toThrow(
      'unsupported',
    )
    // A host grant without a registered transport could never send.
    await expect(Runtime.create({ permissions: { net: ['example.org'] } })).rejects.toThrow(
      'unsupported',
    )
    await expect(
      Runtime.create({ tools: [javascript({ module, lib: ['node'] })] }),
    ).rejects.toThrow('unsupported')
    await expect(
      Runtime.create({ tools: [javascript({ module, lib: ['web', 'esnext.intl'] })] }),
    ).rejects.toThrow('unsupported')
    await expect(
      Runtime.create({ tools: [javascript({ lib: ['bogus' as 'web'] })] }),
    ).rejects.toThrow('Unknown library')
    // @ts-expect-error The per-image runtime policy is gone.
    expect(() => javascript({ runtime: {} })).toThrow('unsupported')
    await expect(
      // @ts-expect-error Reject legacy tools on untyped calls.
      turn(os, { source: '', tools: { __zembedFetch: () => null } }),
    ).rejects.toMatchObject({ code: 'invalid-json' })
  })

  test('selects the syntax and keeps cells independent on one supplied module', async () => {
    const bytes = await Fs.readFile(new URL('./internal/zembed-core.wasm', import.meta.url))
    await using runtime = await Runtime.create({
      tools: [javascript({ module: await WebAssembly.compile(bytes) })],
    })
    const cell = runtime.js.spawn(`const n:number=await tools.get(); text(n)`, { typescript: true })
    try {
      expect(await turn(runtime, { source: `text(load('x'))`, stored: { x: 9 } })).toStrictEqual({
        logs: [],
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
    expect(() => runtime.js.restore({ snapshot: new Uint8Array(10) })).toThrow(
      expect.objectContaining({ code: 'restore' }),
    )
  })
})

describe('spawn', () => {
  test('reports a finished value in the state and in the loop result', async () => {
    await using runtime = await Runtime.create({
      tools: [tool({ name: 'gate', actions: { pass: () => 6 } })],
    })
    const done = runtime.js.spawn('6 * 7')
    expect(done.state).toStrictEqual({ events: [], pending: [], status: 'ok', value: 42 })
    done.close()
    const printed = runtime.js.spawn('text(42)')
    expect(printed.state).toStrictEqual({
      events: [{ text: '42', type: 'text' }],
      pending: [],
      status: 'ok',
    })
    printed.close()
    const cell = runtime.js.spawn(`console.warn('w'); return { n: (await tools.gate.pass()) * 7 }`)
    for await (const state of cell) throw new Error(`Unexpected ${state.status}`)
    expect(cell.result).toStrictEqual({
      logs: [{ level: 'warn', text: 'w' }],
      output: [],
      status: 'ok',
      stored: {},
      value: { n: 42 },
    })
  })

  test('leaves nested JavaScript for the manual caller to settle', async () => {
    await using owner = await Runtime.create()
    const source = `text(await tools.js.exec('text(42)', { tools: ['js'] }))`
    const cell = owner.js.spawn(source, { id: 'turn-1' })
    try {
      const input = { source: 'text(42)', tools: ['js'] }
      expect(cell.state.pending).toStrictEqual([
        { id: 1, input, name: 'js.exec', operationId: 'turn-1/1', type: 'tool' },
      ])
      expect(cell.resolve({ id: 1, value: 21 })).toStrictEqual({
        events: [{ text: '21', type: 'text' }],
        pending: [],
        status: 'ok',
      })
    } finally {
      cell.close()
    }
  })

  test('runs supplied tools and timers in for await and yields only the host calls', async () => {
    await using runtime = await Runtime.create({
      tools: [
        tool({ name: 'math', actions: { add: (n: Json) => Number(n) + 1 } }),
        tool({ name: 'slow', actions: { get: async () => 7 } }),
      ],
    })
    const source = `
      const t = await new Promise(r => setTimeout(() => r('timer'), 5))
      const [a, b] = await Promise.all([tools.slow.get(), tools.read({ path: 'a' })])
      const child = await tools.js.exec('text(6 * 7)', { tools: ['js'] })
      text([t, a, b, await tools.math.add(1), child.output[0].text])`
    const cell = runtime.js.spawn(source)
    const seen: Json[] = []
    const snapshots: Uint8Array[] = []
    for await (const state of cell) {
      seen.push(state.pending.map((call) => (call.type === 'tool' ? call.name : 'timer')))
      snapshots.push(cell.snapshot())
      for (const call of state.pending) cell.resolve({ id: call.id, value: 'B' })
    }
    const text = '["timer",7,"B",2,"42"]'
    expect(seen).toStrictEqual([['read']])
    expect(cell.result).toStrictEqual({
      logs: [],
      output: [{ text, type: 'text' }],
      status: 'ok',
      stored: {},
    })
    // The snapshot holds no supplied call in flight, so the restored cell runs each one once.
    const restored = runtime.js.restore({ snapshot: snapshots[0]! })
    for await (const state of restored)
      for (const call of state.pending) restored.resolve({ id: call.id, value: 'B' })
    expect(restored.result?.output).toStrictEqual([{ text, type: 'text' }])
  })

  test('steps with next and closes the cell on an unanswered pass', async () => {
    await using runtime = await Runtime.create({
      tools: [tool({ name: 'math', actions: { add: (n: Json) => Number(n) + 1 } })],
    })
    const cell = runtime.js.spawn(
      'const n = await tools.math.add(1); text(n + await tools.other())',
      { id: 'turn-2' },
    )
    // The supplied call runs inside next, so only the host's call is pending.
    const first = await cell.next()
    expect(first?.pending).toStrictEqual([
      { id: 2, input: null, name: 'other', omitted: true, operationId: 'turn-2/2', type: 'tool' },
    ])
    expect(cell.result).toBeUndefined()
    expect(cell.snapshot().length).toBeGreaterThan(0)
    cell.resolve({ id: 2, value: 40 })
    expect(await cell.next()).toBeUndefined()
    expect(cell.result?.output).toStrictEqual([{ text: '42', type: 'text' }])
    expect(await cell.next()).toBeUndefined()
    cell.close()

    const stuck = runtime.js.spawn('await tools.other()')
    expect((await stuck.next())?.status).toBe('waiting')
    await expect(stuck.next()).rejects.toThrow(expect.objectContaining({ code: 'unanswered' }))
    expect(() => stuck.resolve({ id: 1, value: 1 })).toThrow(
      expect.objectContaining({ code: 'closed' }),
    )
  })

  test('closes on break, refuses a busy snapshot, needs an answer each pass', async () => {
    let finish = (_value: Json) => {}
    await using runtime = await Runtime.create({
      tools: [
        tool({ name: 'slow', actions: { get: () => new Promise<Json>((r) => (finish = r)) } }),
      ],
    })
    const early = runtime.js.spawn('await tools.other(); text(1)')
    for await (const _ of early) break
    expect(() => early.snapshot()).toThrow('closed')

    const stuck = runtime.js.spawn('await tools.other()')
    await expect(async () => {
      for await (const _ of stuck) continue
    }).rejects.toThrow(expect.objectContaining({ code: 'unanswered' }))

    const busy = runtime.js.spawn('text(await tools.slow.get())')
    const step = busy[Symbol.asyncIterator]().next()
    await expect(busy.checkpoint()).rejects.toMatchObject({ code: 'busy' })
    await new Promise((resolve) => setTimeout(resolve, 1))
    expect(() => busy.snapshot()).toThrow(expect.objectContaining({ code: 'busy' }))
    finish(9)
    expect((await step).done).toBe(true)
    expect(busy.result?.output).toStrictEqual([{ text: '9', type: 'text' }])

    // A host that drives the cell by hand still answers supplied calls itself.
    const hand = runtime.js.spawn('text(await tools.slow.get())')
    expect(hand.resolve({ id: 1, value: 3 }).events).toStrictEqual([{ text: '3', type: 'text' }])

    const timed = runtime.js.spawn("await new Promise(r => setTimeout(r, 1)); text('fired')", {
      timers: 'manual',
    })
    const fired: Json[] = []
    for await (const state of timed) {
      fired.push(state.pending)
      timed.resolve({ id: 1, value: null })
    }
    expect(fired).toStrictEqual([[{ delayMs: 1, id: 1, type: 'timer' }]])
    expect(timed.result?.output).toStrictEqual([{ text: 'fired', type: 'text' }])

    // A host that owns time decides how long a cell with nothing pending waits.
    const idle = runtime.js.spawn('await new Promise(() => {})', { timers: 'manual' })
    const quiet = await idle[Symbol.asyncIterator]().next()
    expect(quiet.value).toStrictEqual({ events: [], pending: [], status: 'waiting' })
    const snapshot = idle.snapshot().slice()
    idle.close()
    // The restored cell keeps waiting, though restore leaves timers automatic.
    const thawed = runtime.js.restore({ snapshot })
    expect(thawed.state).toStrictEqual({ events: [], pending: [], status: 'waiting' })
    thawed.close()
  })

  test('erases types by default and parses JavaScript when a cell or turn opts out', async () => {
    await using runtime = await Runtime.create()
    const source = 'const n: number = 2; text(n)'
    const typed = runtime.js.spawn(source)
    const plain = runtime.js.spawn(source, { typescript: false })
    const session = runtime.js.session.create()
    try {
      expect(typed.state.events).toStrictEqual([{ type: 'text', text: '2' }])
      expect(plain.state.status).toBe('failed')
      expect((await session.exec(source)).output).toStrictEqual([{ type: 'text', text: '2' }])
      expect((await session.exec(source, { typescript: false })).status).toBe('failed')
    } finally {
      typed.close()
      plain.close()
      session.close()
    }
  })

  test('distinguishes missing inputs from null without treating tools as a promise', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const single = runtime.js.spawn('await tools.jobs.run(); await tools.t(null)', {
      id: 'turn-3',
    })
    const only = { type: 'tool', input: null, name: 'jobs.run', id: 1, omitted: true }
    expect(single.state.pending).toStrictEqual([{ ...only, operationId: 'turn-3/1' }])
    const snapshot = single.snapshot()
    single.close()
    const restored = runtime.js.restore({ snapshot })
    try {
      // A raw snapshot holds no run name, so the restored calls carry no operation ID.
      expect(restored.state.pending).toStrictEqual([only])
      expect(restored.resolve({ id: 1, value: 0 }).pending).toStrictEqual([
        { type: 'tool', input: null, name: 't', id: 2 },
      ])
    } finally {
      restored.close()
    }
    const cell = runtime.js.spawn(
      `await tools; await Promise.all([tools.t(null), tools.t(), tools.t(undefined)])`,
      { id: 'turn-9' },
    )
    try {
      const call = { type: 'tool', input: null, name: 't' }
      const pending = [
        { ...call, id: 1, operationId: 'turn-9/1' },
        { ...call, id: 2, omitted: true, operationId: 'turn-9/2' },
        { ...call, id: 3, omitted: true, operationId: 'turn-9/3' },
      ]
      expect(cell.state).toStrictEqual({ events: pending, pending, status: 'waiting' })
    } finally {
      cell.close()
    }
  })

  test('orders effects and removes a timer without settling a tool', async () => {
    await using runtime = await Runtime.create({ tools: [javascript({ typescript: false })] })
    const cell = runtime.js.spawn(
      `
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
      { id: 'turn-4' },
    )
    try {
      const call = { type: 'tool', id: 2, name: 'read', input: { x: 1 }, operationId: 'turn-4/2' }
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
    expect(() => runtime.js.spawn('', { limits: { memoryBytes: 2 ** 32 } })).toThrow('limit')
  })
})

describe('manual scripts', () => {
  test('keeps the order of sibling requests when an earlier script advances', async () => {
    await using box = await Runtime.create({ tools: [sh()] })
    const cell = box.js.spawn(`
      const left = tools.sh.exec('pack; label')
      const right = tools.sh.exec('quote')
      const winner = await Promise.race([left, right])
      text(winner.stdout)
      await Promise.all([left, right])
      text('packed')
      await tools.send()`)
    const first = await cell.next()
    cell.resolve({ id: first!.pending[0]!.id, value: { status: 0 } })
    const wait = await cell.next()
    expect(wait?.pending).toMatchObject([
      { input: { argv: ['quote'] } },
      { input: { argv: ['label'] } },
    ])
    expect(() => cell.snapshot()).toThrow(expect.objectContaining({ code: 'unsupported' }))
    const checkpoint = await cell.checkpoint()
    cell.close()

    const resumed = box.js.restore({ checkpoint })
    const next = await resumed.next()
    expect(next?.pending).toStrictEqual(wait?.pending)
    resumed.resolve({ id: next!.pending[0]!.id, value: { status: 0, stdout: 'quote' } })
    resumed.resolve({ id: next!.pending[1]!.id, value: { status: 0, stdout: 'label' } })
    const send = await resumed.next()
    const output = [
      { text: 'quote', type: 'text' },
      { text: 'packed', type: 'text' },
    ]
    expect(send?.events).toStrictEqual([...output, send!.pending[0]])
    const last = box.js.restore({ checkpoint: await resumed.checkpoint() })
    resumed.close()
    expect((await last.next())?.events).toStrictEqual([])
    last.resolve({ id: send!.pending[0]!.id, value: true })
    expect(await last.next()).toBeUndefined()
    expect(last.result?.output).toStrictEqual(output)
    last.close()
  })

  test('runs only reached commands and replays the original file observations', async () => {
    const deterministic = { seed: 42, startedAt: 1 }
    const source = `false && skip; echo once >> log; export CITY=Lisbon
      printf box | freight quote 2>&1 | tail -1; cat log`
    await using box = await Runtime.create({ tools: [sh()] })
    const order = box.sh.spawn(source, { deterministic, id: 'order-1' })
    const wait = await order.next()
    expect(wait?.pending).toMatchObject([
      {
        input: { argv: ['freight', 'quote'], cwd: '/work', env: { CITY: 'Lisbon' }, stdin: 'box' },
        name: 'sh.command',
      },
    ])
    const checkpoint = await order.checkpoint()
    order.close()
    const resumed = box.sh.restore({ checkpoint })
    expect(await resumed.next()).toStrictEqual({ ...wait, events: [] })
    const id = wait!.pending[0]!.id
    expect(() => resumed.resolve({ id, value: { status: 256 } })).toThrow()
    resumed.resolve({ id, value: { status: 0, stdout: '3\n7\n' } })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: '7\nonce\n' })
    const answers = resumed.takeAnswers()
    resumed.close()

    await using next = await Runtime.create({ tools: [sh()] })
    const replay = next.sh.spawn(source, { answers, deterministic, id: 'order-1' })
    expect(await replay.next()).toBeUndefined()
    expect(replay.result?.value).toStrictEqual(resumed.result?.value)
    replay.close()
    expect((await next.sh.exec('test -f log')).exitCode).toBe(1)
    expect(() =>
      next.sh.spawn(source.replace('quote', 'buy'), { answers, deterministic, id: 'order-1' }),
    ).toThrow(expect.objectContaining({ code: 'diverged' }))
    expect((await next.sh.exec('freight quote')).exitCode).toBe(127)
  })

  test('preserves both delivery orders across every restart between two script replies', async () => {
    const source = `
      const build = tools.sh.exec('printf B >> log; build')
      const lint = tools.sh.exec(\`python -c 'print(tools.lint("src"))'\`)
      const first = await Promise.race([build, lint])
      text(first.stdout.trim())
      await Promise.all([build, lint])
      return await tools.fs.readFile('log', 'utf8')`
    const open = () => Runtime.create({ tools: [sh(), python()] })
    // Bit i replaces the Brain after it journals reply i but before it delivers it.
    for (const winner of ['build', 'lint']) {
      for (let restarts = 0; restarts < 4; restarts++) {
        let box = await open()
        let cell = box.js.spawn(source)
        try {
          const calls = (await cell.next())!.pending
          expect(calls).toMatchObject([{ name: 'sh.command' }, { name: 'lint' }])
          const replies = [
            { id: calls[0]!.id, value: { status: 0, stdout: 'build' } },
            { id: calls[1]!.id, value: 'lint' },
          ]
          if (winner === 'lint') replies.reverse()
          for (const [i, reply] of replies.entries()) {
            if (restarts & (1 << i)) {
              const checkpoint = await cell.checkpoint()
              cell.close()
              await box.close()
              box = await open()
              cell = box.js.restore({ checkpoint, replies: [reply] })
            } else cell.resolve(reply)
            const wait = await cell.next()
            if (i === 0) expect(wait?.pending).toMatchObject([{ id: replies[1]!.id }])
            else expect(wait).toBeUndefined()
          }
          expect(cell.result).toStrictEqual({
            logs: [],
            output: [{ text: winner, type: 'text' }],
            status: 'ok',
            stored: {},
            value: 'B',
          })
        } finally {
          cell.close()
          await box.close()
        }
      }
    }
  })

  test('passes a Python call any JSON result, as a JavaScript call receives', async () => {
    const sent: unknown[] = []
    await using box = await Runtime.create({
      tools: [
        python(),
        tool({
          name: 'freight',
          actions: { quote: () => ({ days: 7 }), send: (input) => sent.push(input) },
        }),
      ],
    })
    using order = box.py.spawn(`tools.freight.send(tools.freight.quote('Lisbon')['days'])`)
    expect(await order.next()).toBeUndefined()
    expect(sent).toStrictEqual([7])
  })

  test('settles registered Python actions once before yielding a Hand request', async () => {
    const quoted: string[] = []
    await using box = await Runtime.create({
      tools: [
        python(),
        tool({
          name: 'freight',
          actions: {
            quote: (city: string) => {
              quoted.push(city)
              return '7'
            },
          },
        }),
      ],
    })
    const order = box.py.spawn(
      `fee = tools.freight.quote(input())
try:
    print(tools.approve(fee))
except RuntimeError as error:
    print(error)`,
      { stdin: 'Lisbon\n' },
    )
    const wait = await order.next()
    expect(wait?.pending).toMatchObject([{ input: '7', name: 'approve' }])
    const checkpoint = await order.checkpoint()
    order.close()
    const resumed = box.py.restore({ checkpoint })
    for await (const state of resumed)
      resumed.reject({ id: state.pending[0]!.id, message: 'declined' })
    expect(quoted).toStrictEqual(['Lisbon'])
    expect(resumed.result?.value?.stdout).toBe('declined\n')
    resumed.close()
  })
})

describe('restore', () => {
  test('names each call with an operation ID that a restore and an action keep', async () => {
    const seen: string[] = []
    const tools = [
      sh(),
      tool({
        name: 'ops',
        actions: {
          leaf: (_: Json, { operationId }) => {
            seen.push(operationId)
            return 1
          },
          nest: async (_: Json, { operationId, runtime }) => {
            seen.push(operationId)
            await runtime.ops!.leaf!()
            return 2
          },
        },
      }),
    ]
    await using box = await Runtime.create({ tools })
    await box.js.exec(
      'await tools.ops.leaf(); await tools.js.exec("await tools.ops.leaf()"); await tools.ops.nest()',
      { id: 'turn-7' },
    )
    expect(seen).toStrictEqual(['turn-7/1', 'turn-7/2/1', 'turn-7/3', 'turn-7/3/1'])

    const source = `await Promise.all([tools.inspect('root'), tools.js.exec("return await tools.inspect('A')")])`
    using cell = box.js.spawn(source, { id: 'turn-8' })
    const ids = (await cell.next())!.pending.map((call) => call.type === 'tool' && call.operationId)
    expect(ids.toSorted()).toStrictEqual(['turn-8/1', 'turn-8/2/1'])
    const checkpoint = await cell.checkpoint()
    await using next = await Runtime.create({ tools })
    using resumed = next.js.restore({ checkpoint })
    const again = (await resumed.next())!.pending.map(
      (call) => call.type === 'tool' && call.operationId,
    )
    expect(again).toStrictEqual(ids)

    using script = box.sh.spawn('cargo test', { id: 'turn-9' })
    expect((await script.next())?.pending).toMatchObject([
      { name: 'sh.command', operationId: 'turn-9/2147483648' },
    ])
  })

  test('keeps the same leaf across two restarts without exposing parent waiters', async () => {
    const child = `
      const first = tools.check('a'), second = tools.check('b')
      text(await first)
      return [await second, await tools.check('c').catch(e => e.message)]`
    const parent = `return (await tools.js.exec(${JSON.stringify(child)}))`
    await using box = await Runtime.create()
    using cell = box.js.spawn(`return (await tools.js.exec(${JSON.stringify(parent)})).value`)
    const [a, b] = (await cell.next())!.pending
    expect(a).toMatchObject({ input: 'a', name: 'check' })
    expect(b).toMatchObject({ input: 'b', name: 'check' })
    expect(() => cell.snapshot()).toThrow(expect.objectContaining({ code: 'unsupported' }))
    const saved = await cell.checkpoint()
    expect(() => box.js.restore({ checkpoint: saved, replies: [{ id: 1, value: 0 }] })).toThrow(
      expect.objectContaining({ code: 'unknown-call' }),
    )

    await using next = await Runtime.create()
    using resumed = next.js.restore({ checkpoint: saved, replies: [{ id: a!.id, value: 'ok' }] })
    expect((await resumed.next())?.pending).toStrictEqual([b])
    const checkpoint = await resumed.checkpoint()
    await using last = await Runtime.create()
    using final = last.js.restore({ checkpoint })
    expect(await final.next()).toStrictEqual({ events: [], pending: [b], status: 'waiting' })
    final.resolve({ id: b!.id, value: 7 })
    const c = (await final.next())!.pending[0]!
    expect(c).toMatchObject({ input: 'c', name: 'check' })
    expect([a!.id, b!.id]).not.toContain(c.id)
    final.reject({ id: c.id, message: 'late' })
    expect(await final.next()).toBeUndefined()
    expect(final.result).toMatchObject({
      status: 'ok',
      value: { output: [{ text: 'ok', type: 'text' }], status: 'ok', value: [7, 'late'] },
    })
  })

  test('checks every reply before delivery and preserves the winner of a race', async () => {
    const winners: string[] = []
    await using box = await Runtime.create({
      tools: [tool({ name: 'audit', actions: { record: (name: string) => winners.push(name) } })],
    })
    using cell = box.js.spawn(`
      const first = tools.left().catch(error => error.message)
      const second = tools.right().catch(error => error.message)
      const winner = await Promise.race([first, second])
      await tools.audit.record(winner)
      return [winner, await first]`)
    await cell.next()
    const checkpoint = await cell.checkpoint()
    const right = { id: 2, value: 'right' }
    for (const id of [2, 3]) {
      expect(() => box.js.restore({ checkpoint, replies: [right, { id, value: null }] })).toThrow(
        expect.objectContaining({ code: 'unknown-call' }),
      )
    }
    using resumed = box.js.restore({ checkpoint, replies: [right, { id: 1, message: 'no' }] })
    right.value = 'changed'
    expect(() => resumed.resolve(right)).toThrow(expect.objectContaining({ code: 'busy' }))
    expect(winners).toStrictEqual([])
    expect(await resumed.next()).toBeUndefined()
    expect(winners).toStrictEqual(['right'])
    expect(resumed.result).toMatchObject({ status: 'ok', value: ['right', 'no'] })
  })

  test('restores a clean wait without repeating output or invoking a new registration', async () => {
    await using runtime = await Runtime.create()
    const order = runtime.js.spawn(`text('draft'); text(48 + await tools.freight.quote('Lisbon'))`)
    await expect(order.checkpoint()).rejects.toMatchObject({ code: 'not-paused' })
    const wait = await order.next()
    const checkpoint = await order.checkpoint()
    order.close()

    const quotes: string[] = []
    await using changed = await Runtime.create({
      tools: [tool({ name: 'freight', actions: { quote: () => quotes.push('sent') } })],
    })
    expect(() => changed.js.restore({ checkpoint })).toThrow(
      expect.objectContaining({ code: 'stale-snapshot' }),
    )
    expect(quotes).toStrictEqual([])

    await using next = await Runtime.create()
    const resumed = next.js.restore({ checkpoint })
    checkpoint.fill(0)
    expect(() => next.js.restore({ checkpoint })).toThrow(
      expect.objectContaining({ code: 'restore' }),
    )
    expect(await resumed.next()).toStrictEqual({ ...wait, events: [] })
    resumed.resolve({ id: 1, value: 7 })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result?.output).toStrictEqual([
      { text: 'draft', type: 'text' },
      { text: '55', type: 'text' },
    ])
    resumed.close()
  })

  test("refuses another release's checkpoint by its format, spec version or fingerprint", async () => {
    await using runtime = await Runtime.create()
    const order = runtime.js.spawn(`return 48 + await tools.freight('Lisbon')`)
    await order.next()
    const checkpoint = await order.checkpoint()
    order.close()
    // The header and checksum as the versioning spec lays them out.
    expect(new TextDecoder().decode(checkpoint.subarray(0, 4))).toBe('ZCP5')
    expect(new DataView(checkpoint.buffer).getUint32(4, true)).toBe(Runtime.specVersion)
    const changed = (edit: (view: DataView) => void) => {
      const bytes = checkpoint.slice()
      edit(new DataView(bytes.buffer))
      const end = bytes.length - 32
      bytes.set(Crypto.createHash('sha256').update(bytes.subarray(0, end)).digest(), end)
      return bytes
    }
    const edits = {
      fingerprint: (view: DataView) => view.setUint8(8, view.getUint8(8) ^ 1),
      format: (view: DataView) => view.setUint8(3, 0x34),
      'spec-version': (view: DataView) => view.setUint32(4, Runtime.specVersion + 1, true),
    }
    for (const [reason, edit] of Object.entries(edits))
      expect(() => runtime.js.restore({ checkpoint: changed(edit) })).toThrow(
        expect.objectContaining({ code: 'incompatible', name: 'Errors.IncompatibleError', reason }),
      )
    using resumed = runtime.js.restore({ checkpoint })
    resumed.resolve({ id: 1, value: 7 })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result).toMatchObject({ status: 'ok', value: 55 })
  })

  test('refuses a stale workspace before capturing or repeating a private append', async () => {
    const store = memory()
    await using runtime = await Runtime.create({ store })
    const cell = runtime.js.spawn(`
      await tools.build(); await tools.fs.appendFile('log', 'P'); await tools.review()`)
    await cell.next()
    const checkpoint = await cell.checkpoint()
    cell.resolve({ id: 1, value: null })
    expect((await cell.next())?.pending[0]).toMatchObject({ name: 'review' })
    await runtime.fs.appendFile('log', 'Q')
    await expect(cell.checkpoint()).rejects.toMatchObject({ code: 'stale-snapshot' })
    cell.close()
    await using next = await Runtime.restore({ store })
    expect(() => next.js.restore({ checkpoint })).toThrow(
      expect.objectContaining({ code: 'stale-snapshot' }),
    )
    expect(await next.fs.readFile('log', 'utf8')).toBe('PQ')
  })

  test('reads the restoring runtime workspace and respects a tighter fuel ceiling', async () => {
    const node = () => Runtime.create({ tools: [javascript({ lib: ['node'] })] })
    await using first = await node()
    await first.fs.writeFile('x', 'first')
    const cell = first.js.spawn(`await tools.stop();
        try { text(require('fs').readFileSync('x','utf8')) } catch { text('denied') }
        for(let i=0;i<100000;i++) {}`)
    const snapshot = cell.snapshot().slice()
    cell.close()
    await using empty = await node()
    await using owner = await node()
    await owner.fs.writeFile('x', 'ok')
    const sliced = owner.js.restore({ snapshot, limits: { slice: 1000 } })
    try {
      expect(sliced.resolve({ id: 1, value: null }).status).toBe('paused')
    } finally {
      sliced.close()
    }
    // A snapshot carries no workspace authority. Each restore reads its own runtime.
    for (const [host, limits, expected] of [
      [empty, undefined, 'denied'],
      [owner, undefined, 'ok'],
      [owner, { maxChecks: 1 }, undefined],
    ] as const) {
      const restored = host.js.restore({ snapshot, ...(limits && { limits }) })
      try {
        const result = restored.resolve({ id: 1, value: null })
        if (limits) expect(result).toMatchObject({ limit: 'fuel', status: 'limited' })
        else {
          expect(result.status).toBe('ok')
          expect(result.events).toStrictEqual([{ type: 'text', text: expected }])
        }
      } finally {
        restored.close()
      }
    }
  })

  test('recovers pending calls without repeating effects', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const cell = runtime.js.spawn(`store('x',7);text(await tools.a(load('x')))`)
    const snapshot = cell.snapshot()
    cell.close()
    const restored = runtime.js.restore({ snapshot })
    try {
      // The pending list carries the call. Only the stored value becomes an event.
      expect(restored.state).toStrictEqual({
        events: [{ type: 'store', key: 'x', value: 7 }],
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

  test('repeats a deterministic cell across a restore and keeps its clock floor', async () => {
    // The runtime clock reads 41, below `startedAt` and each `now`, so the clock moves only with
    // `now`. The random source would draw 0.125 and 0x11 bytes, which a deterministic cell skips.
    const clock = { wall: () => 41, monotonic: () => 9 }
    const random = {
      number: () => 0.125,
      bytes: (length: number) => new Uint8Array(length).fill(17),
    }
    await using runtime = await Runtime.create({
      clock,
      random,
      tools: [javascript({ lib: ['web'] })],
    })
    const source = `const before = [Date.now(), performance.now(), Math.random()]
await tools.wait()
const bytes = crypto.getRandomValues(new Uint8Array(4)).toHex()
await tools.wait()
text(JSON.stringify([...before, Date.now(), performance.now(), bytes, Math.random()]))`
    const deterministic = { seed: 42, startedAt: 1000 }
    const straight = runtime.js.spawn(source, { deterministic })
    straight.resolve({ id: 1, value: null, now: 2500 })
    const first = straight.resolve({ id: 2, value: null, now: 500 })
    straight.close()
    expect(first.status).toBe('ok')
    const [text] = first.events as readonly { text: string }[]
    const values = JSON.parse(text!.text) as readonly (number | string)[]
    expect(values.slice(0, 2)).toStrictEqual([1000, 0])
    expect(values.slice(3, 5)).toStrictEqual([2500, 1500])
    expect(values[2]).not.toBe(0.125)
    expect(values[5]).not.toBe('11111111')

    const cell = runtime.js.spawn(source, { deterministic })
    cell.resolve({ id: 1, value: null, now: 2500 })
    const snapshot = cell.snapshot()
    cell.close()
    const restored = runtime.js.restore({ snapshot })
    try {
      expect(restored.resolve({ id: 2, value: null, now: 500 })).toStrictEqual(first)
    } finally {
      restored.close()
    }
    expect(() => runtime.js.spawn('', { deterministic: { seed: 0, startedAt: 0 } })).toThrow(
      expect.objectContaining({ code: 'limit' }),
    )
    expect(() => runtime.js.spawn('', { deterministic: { seed: 1, startedAt: -1 } })).toThrow(
      expect.objectContaining({ code: 'limit' }),
    )
    // A bigint seed keeps every bit, though 2^60 and 2^60 + 1 round to one double.
    const draw = (seed: bigint) => {
      using drawn = runtime.js.spawn('text(Math.random())', {
        deterministic: { seed, startedAt: 0 },
      })
      return drawn.state.events
    }
    expect(draw(2n ** 60n)).not.toStrictEqual(draw(2n ** 60n + 1n))
  })

  test('replays Node observations without reading or appending again', async () => {
    await using runtime = await Runtime.create({
      files: { '/work/log': 'A' },
      tools: [javascript({ lib: ['node'] })],
    })
    const deterministic = { seed: 7, startedAt: 1000 }
    const source = `const fs = require('fs')
      const before = fs.readFileSync('log', 'utf8')
      fs.appendFileSync('log', 'B')
      await tools.review(before)`
    const cell = runtime.js.spawn(source, { deterministic })
    const answers = JSON.parse(JSON.stringify(cell.takeAnswers())) as Answer[]
    cell.close()
    await runtime.fs.appendFile('log', 'C')
    const again = runtime.js.spawn(source, { answers, deterministic, id: 'turn-5' })
    expect(again.state.pending).toStrictEqual([
      { id: 1, input: 'A', name: 'review', operationId: 'turn-5/1', type: 'tool' },
    ])
    expect(again.takeAnswers()).toStrictEqual(answers)
    again.close()
    expect(() =>
      runtime.js.spawn(source.replace("'B'", "'X'"), { answers, deterministic, id: 'turn-5' }),
    ).toThrow(expect.objectContaining({ code: 'diverged' }))
    expect(() =>
      runtime.js.spawn(source, { answers: answers.slice(0, -1), deterministic, id: 'turn-5' }),
    ).toThrow(expect.objectContaining({ code: 'diverged' }))
    expect(await runtime.fs.readFile('log', 'utf8')).toBe('ABC')
  })

  test('checkpoints a wait after a file call clears an automatic timer', async () => {
    await using box = await Runtime.create()
    using cell = box.js.spawn(`const timer = setTimeout(() => {}, 5000)
      await tools.fs.writeFile('log', 'A')
      clearTimeout(timer)
      await tools.check()`)
    const wait = await cell.next()
    expect(wait?.pending).toMatchObject([{ name: 'check' }])
    using resumed = box.js.restore({ checkpoint: await cell.checkpoint() })
    expect((await resumed.next())?.pending).toStrictEqual(wait?.pending)
  })

  test('replays a completed JavaScript child without running its tools again', async () => {
    const deterministic = { seed: 7, startedAt: 1000 }
    const source = `const child = await tools.js.exec(\`
      await tools.fs.appendFile('log', 'P')
      return await tools.build()\`)
      await tools.sh.exec('test-runner')
      await tools.review(child.value)`
    await using box = await Runtime.create({ tools: [javascript(), sh()] })
    using first = box.js.spawn(source, { deterministic, id: 'turn-6' })
    const build = (await first.next())!.pending[0]!
    expect(build).toMatchObject({ name: 'build' })
    const checkpoint = await first.checkpoint()

    await using next = await Runtime.create({ tools: [javascript(), sh()] })
    using resumed = next.js.restore({ checkpoint, replies: [{ id: build.id, value: 'passed' }] })
    const shell = (await resumed.next())!.pending[0]!
    expect(shell).toMatchObject({ name: 'sh.command' })
    expect(shell.id).not.toBe(build.id)
    const prefix = resumed.takeAnswers()
    // Command lookup records its own file observations after the child returns.
    expect(prefix.slice(0, 3)).toMatchObject([
      { call: { input: 1, name: 'js.leaf' }, sync: true },
      { call: { id: 1, name: 'js.exec' }, value: { value: 'passed' } },
      { call: { name: 'script.start' }, sync: true },
    ])
    expect(() =>
      next.js.spawn(source, { answers: prefix.slice(0, 1), deterministic, id: 'turn-6' }),
    ).toThrow(expect.objectContaining({ code: 'diverged' }))
    // A replay under the run's name issues the same operation IDs as the restored checkpoint.
    using atShell = next.js.spawn(source, { answers: prefix, deterministic, id: 'turn-6' })
    expect((await atShell.next())?.pending).toStrictEqual([shell])
    expect(atShell.takeAnswers()).toStrictEqual(prefix)
    resumed.resolve({ id: shell.id, value: { status: 0 } })
    const wait = await resumed.next()
    expect(wait?.pending).toMatchObject([{ input: 'passed', name: 'review' }])
    const answers = [...prefix, ...resumed.takeAnswers()]
    using replay = next.js.spawn(source, { answers, deterministic, id: 'turn-6' })
    expect((await replay.next())?.pending).toStrictEqual(wait?.pending)
    expect(await next.fs.readFile('log', 'utf8')).toBe('P')
  })

  test('replays a deterministic cell from its answers or reports where it diverged', async () => {
    const tracks: Json[] = []
    // The clock reads 41, below every `now`, so both runs read the same time.
    await using runtime = await Runtime.create({
      clock: { monotonic: () => 9, wall: () => 41 },
      tools: [
        javascript({ lib: ['web'] }),
        tool({ name: 'math', actions: { price: (input) => Number(input) * 21 } }),
        tool({
          actions: {
            track(input) {
              tracks.push(input)
              if (!input) throw new Error('empty')
              return `${input}!`
            },
          },
          name: 'music',
          sync: true,
        }),
      ],
    })
    // The first sync call runs in the first step, the failed one after a settle.
    const source = `const k = tools.music.track('kick')
const r = Math.random()
const a = await tools.math.price(2)
let e = ''
try { await tools.ask('x') } catch (error) { e = error.message }
let f = ''
try { tools.music.track('') } catch (error) { f = error.message }
const b = await tools.ask({ n: a })
const end = await tools.ask('end')
text(JSON.stringify([k, r, a, e, f, b, Date.now(), end, tools.music.track('hat')]))`
    const deterministic = { seed: 7, startedAt: 1000 }
    const cell = runtime.js.spawn(source, { deterministic })
    let answers: ReturnType<Cell['takeAnswers']> = []
    let pass = 0
    for await (const state of cell) {
      const id = state.pending[0]!.id
      pass++
      if (pass === 1) cell.reject({ id, message: 'no' })
      if (pass === 2) cell.resolve({ id, now: 3000, value: 5 })
      if (pass !== 3) continue
      answers = cell.takeAnswers()
      cell.resolve({ id, value: 'done' })
    }
    const output = cell.result?.output
    // The loop's own answer to the supplied price call is recorded with the host's answers, and
    // each sync tool call in the order the guest made it.
    const kick = { id: 0, input: 'kick', name: 'music.track', type: 'tool' } as const
    expect(answers).toStrictEqual([
      { call: kick, sync: true, value: 'kick!' },
      { call: { id: 1, input: 2, name: 'math.price', type: 'tool' }, value: 42 },
      { call: { id: 2, input: 'x', name: 'ask', type: 'tool' }, message: 'no' },
      { call: { ...kick, input: '' }, message: 'Tool failed', sync: true },
      { call: { id: 3, input: { n: 42 }, name: 'ask', type: 'tool' }, now: 3000, value: 5 },
    ])
    expect(tracks).toStrictEqual(['kick', '', 'hat'])
    // The answers survive JSON, and the replay stops at the call the original run waited on.
    const stored = JSON.parse(JSON.stringify(answers)) as typeof answers
    const again = runtime.js.spawn(source, { answers: stored, deterministic, id: 'turn-7' })
    expect(again.state).toStrictEqual({
      events: [],
      pending: [{ id: 4, input: 'end', name: 'ask', operationId: 'turn-7/4', type: 'tool' }],
      status: 'waiting',
    })
    expect(again.takeAnswers()).toStrictEqual(answers)
    // The replay answers the sync calls from the tape. Past its end, the tool runs again.
    expect(tracks).toStrictEqual(['kick', '', 'hat'])
    expect(again.resolve({ id: 4, value: 'done' }).events).toStrictEqual(output)
    expect(tracks).toStrictEqual(['kick', '', 'hat', 'hat'])
    expect(again.takeAnswers()).toStrictEqual([
      { call: { id: 4, input: 'end', name: 'ask', type: 'tool' }, value: 'done' },
      { call: { type: 'clock' }, value: [[41, 1]] },
      { call: { ...kick, input: 'hat' }, sync: true, value: 'hat!' },
    ])
    again.close()

    const changed = [
      stored[0]!,
      stored[1]!,
      { ...stored[2]!, call: { ...(stored[2]!.call as Call), input: 'y' } } as Answer,
    ]
    const price = stored[1] as { call: Call; value: Json }
    const moved = [stored[0]!, { ...price, call: { ...price.call, id: 2 } }]
    const extra = [
      ...stored,
      { call: { id: 4, input: 'end', name: 'ask', type: 'tool' as const }, value: 1 },
      stored[0]!,
    ]
    // A changed sync input, a sync call the answers lack and a sync answer the run never asks
    // for each diverge, in the first step and after a settle.
    const snare = [{ ...stored[0]!, call: { ...kick, input: 'snare' } }, ...stored.slice(1)]
    const missing = stored.slice(1)
    const unasked = [stored[0]!, stored[0]!, ...stored.slice(1)]
    const late = [...stored.slice(0, 3), ...stored.slice(4)]
    for (const list of [changed, moved, extra, snare, missing, unasked, late])
      expect(() =>
        runtime.js.spawn(source, { answers: list, deterministic, id: 'turn-7' }),
      ).toThrow(expect.objectContaining({ code: 'diverged' }))
    expect(() => runtime.js.spawn(source, { answers: stored })).toThrow(
      expect.objectContaining({ code: 'limit' }),
    )
    // Without the run's ID, a replay would issue fresh operation IDs for calls a Hand has seen.
    expect(() => runtime.js.spawn(source, { answers: stored, deterministic })).toThrow(
      expect.objectContaining({ code: 'diverged' }),
    )
    expect(tracks).toStrictEqual(['kick', '', 'hat', 'hat'])
    // A cell without a seed records nothing.
    const plain = runtime.js.spawn("await tools.ask('x')")
    plain.resolve({ id: 1, value: null })
    expect(plain.takeAnswers()).toStrictEqual([])
  })

  test('records clock reads in a deterministic cell and replays them in order', async () => {
    // The clock moves 0.5 ms at each read. The reads return 1000.5, 1001, 1001.5, 1002 and
    // 1002.5, which floor to 1000, 1001, 1001, 1002 and 1002. The loop ends at 1002.
    const clock = { reads: 0, time: 1000 }
    const wall = () => {
      clock.reads++
      return (clock.time += 0.5)
    }
    await using runtime = await Runtime.create({
      clock: { monotonic: () => 0, wall },
      tools: [javascript()],
    })
    const source = `const t = Date.now()
while (Date.now() - t < 2) {}
const p = performance.now()
const a = await tools.ask('x')
text(JSON.stringify([t, Date.now(), p, a]))`
    // A frozen clock would spin the loop until these checks run out.
    const deterministic = { seed: 3, startedAt: 1000 }
    const limits = { maxChecks: 1000 }
    const run: [number, number][] = [
      [1000, 1],
      [1001, 2],
      [1002, 2],
    ]
    const cell = runtime.js.spawn(source, { deterministic, limits })
    const first = cell.takeAnswers()
    expect(first).toStrictEqual([{ call: { type: 'clock' }, value: run }])
    const ask = { call: { id: 1, input: 'x', name: 'ask', type: 'tool' }, value: 7 } as const
    const output = [{ type: 'text', text: '[1000,1003,2,7]' }]
    expect(cell.resolve({ id: 1, value: 7 }).events).toStrictEqual(output)
    expect(cell.takeAnswers()).toStrictEqual([ask, { call: { type: 'clock' }, value: [[1003, 1]] }])
    expect(clock.reads).toBe(6)
    cell.close()

    // The replay returns the stored readings without reading the clock.
    const stored = JSON.parse(JSON.stringify(first)) as typeof first
    const again = runtime.js.spawn(source, { answers: stored, deterministic, id: 'turn-8' })
    expect(again.state).toStrictEqual({
      events: [],
      pending: [{ id: 1, input: 'x', name: 'ask', operationId: 'turn-8/1', type: 'tool' }],
      status: 'waiting',
    })
    expect(clock.reads).toBe(6)
    expect(again.takeAnswers()).toStrictEqual(first)
    expect(again.resolve({ id: 1, value: 7 }).events).toStrictEqual(output)
    again.close()

    // A read the answers lack, one read too few or too many, and an empty reading diverge.
    const clocked = (value: [number, number][]) => ({ call: { type: 'clock' as const }, value })
    const fewer = [clocked([run[0]!, run[1]!, [1002, 1]]), ask]
    const more = [clocked([run[0]!, run[1]!, [1002, 3]])]
    const empty = [clocked([[1000, 0]])]
    for (const list of [[ask], fewer, more, empty])
      expect(() =>
        runtime.js.spawn(source, { answers: list, deterministic, id: 'turn-8' }),
      ).toThrow(expect.objectContaining({ code: 'diverged' }))

    // On the host's real clock, a busy wait ends and adds about one reading per millisecond.
    await using real = await Runtime.create({ tools: [javascript()] })
    const busy = real.js.spawn(
      'const t = Date.now(); let n = 0; while (Date.now() - t < 20) n++; text(n)',
      { deterministic },
    )
    expect(busy.state.status).toBe('ok')
    const [reads] = busy.takeAnswers() as unknown as [{ value: [number, number][] }]
    const span = reads.value.at(-1)![0] - reads.value[0]![0]
    const total = reads.value.reduce((sum, reading) => sum + reading[1], 0)
    const [line] = busy.state.events as readonly { text: string }[]
    expect(span).toBeGreaterThanOrEqual(20)
    expect(reads.value.length).toBeLessThanOrEqual(span + 1)
    expect(total).toBe(Number(line!.text) + 2)
    busy.close()
  })

  test("reports a replay's held values, with stores after the last answer, at its first stop", async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const deterministic = { seed: 3, startedAt: 1000 }
    const early = { type: 'store', key: 'early', value: 1 } as const
    const kept = { type: 'store', key: 'k', value: 'kept' } as const
    // The first tape ends with a settle and the second with a clock run. Each run then stores,
    // writes and waits again.
    const cases = [
      {
        held: [early, kept],
        last: 'tool',
        pending: 1,
        source: `store('early', 1)
await tools.ask('x')
store('k', 'kept')
text('after')
await tools.ask('y')`,
      },
      {
        held: [kept],
        last: 'clock',
        pending: 2,
        source: `const t0 = Date.now()
let s = 0
for (let i = 0; i < 1000; i++) s += i
store('k', 'kept')
text('after')
await Promise.all([tools.x(1), tools.y(2)])`,
      },
    ] as const
    for (const { held, last, pending, source } of cases) {
      const cell = runtime.js.spawn(source, { deterministic, id: 'turn-9' })
      if (last === 'tool') cell.resolve({ id: 1, value: 7 })
      const answers = cell.takeAnswers()
      cell.close()
      expect(answers.at(-1)?.call.type).toBe(last)
      const again = runtime.js.spawn(source, { answers, deterministic, id: 'turn-9' })
      // Only stores, so the output and calls the first run reported come once.
      expect(again.state.status).toBe('waiting')
      expect(again.state.pending).toHaveLength(pending)
      expect(again.state.events).toStrictEqual(held)
      again.close()
    }
  })

  test('reports values stored before the snapshot and keeps them in the result', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const cell = runtime.js.spawn(
      "store('k', 'kept'); store('n', 1); text(await tools.wait()); store('n', 2)",
      { timers: 'manual' },
    )
    expect(cell.state.status).toBe('waiting')
    const snapshot = cell.snapshot().slice()
    cell.close()
    const restored = runtime.js.restore({ snapshot })
    const seen: (readonly CellEvent[])[] = []
    for await (const state of restored) {
      seen.push(state.events)
      restored.resolve({ id: state.pending[0]!.id, value: 'done' })
    }
    expect(seen).toStrictEqual([
      [
        { type: 'store', key: 'k', value: 'kept' },
        { type: 'store', key: 'n', value: 1 },
      ],
    ])
    expect(restored.result).toStrictEqual({
      logs: [],
      output: [{ type: 'text', text: 'done' }],
      status: 'ok',
      stored: { k: 'kept', n: 2 },
    })
  })

  test('recovers an older call when a paused thaw reaches its next wait', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const cell = runtime.js.spawn(
      `
      store('j', 'before')
      store('k', 'before')
      const p=tools.slow()
      await tools.fast()
      for(let i=0;i<1000;i++){}
      store('k', 'after')
      text(await p)
    `,
      { limits: { slice: 1000 } },
    )
    resume(cell)
    expect(cell.resolve({ id: 2, value: null }).status).toBe('paused')
    const snapshot = cell.snapshot()
    cell.close()
    const restored = runtime.js.restore({ snapshot })
    try {
      expect(restored.state).toStrictEqual({ events: [], pending: [], status: 'paused' })
      // The first wait reports `j` from before the snapshot, and only the slice's write of `k`.
      expect(resume(restored)).toStrictEqual({
        events: [
          { type: 'store', key: 'j', value: 'before' },
          { type: 'store', key: 'k', value: 'after' },
        ],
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
    await using runtime = await Runtime.create({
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
      await turn(runtime, {
        source: `try {await tools.storage.read()} catch(e){text(e.message)}`,
      }),
    ).toStrictEqual({
      logs: [],
      output: [{ text: 'Tool failed', type: 'text' }],
      status: 'ok',
      stored: {},
    })
  })

  test('refuses an oversized batch before dispatch', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    expect(
      await turn(runtime, {
        source: `
      const requests=[]
      for(let n=0;n<257;n++) requests.push(tools.read(n))
      await Promise.all(requests)
    `,
      }),
    ).toStrictEqual({ status: 'limited', limit: 'operations', logs: [], output: [], stored: {} })
  })

  test('overlaps tools, fires a timer and carries writes across waits', async () => {
    const gate = Promise.withResolvers<number>()
    await using runtime = await Runtime.create({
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
      await turn(runtime, {
        onEvent: (event) => events.push(event.type),
        source: `
      const values:number[]=await Promise.all([tools.gate.first(),tools.gate.second(load('x'))])
      await new Promise(resolve=>setTimeout(resolve,1))
      store('values',values)
      text(values)
      try {await tools.toString()} catch(e){text(e.message)}
    `,
        stored: { x: 2 },
      }),
    ).toStrictEqual({
      logs: [],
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
    await using runtime = await Runtime.create({ tools: [javascript()] })
    expect(await turn(runtime, { source: 'await new Promise(()=>{})' })).toStrictEqual({
      error: { message: 'The cell waits without a pending call.' },
      logs: [],
      output: [],
      status: 'failed',
      stored: {},
    })
    expect(await turn(runtime, { limits: { maxChecks: 1 }, source: 'for(;;){}' })).toStrictEqual({
      status: 'limited',
      limit: 'fuel',
      logs: [],
      output: [],
      stored: {},
    })
  })

  test('lets the host cancel a CPU-bound guest without a tool call', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const controller = new AbortController()
    const result = turn(runtime, {
      signal: controller.signal,
      source: 'for(;;){}',
      limits: { maxChecks: 1_000 },
    })
    controller.abort('stop')
    await expect(result).resolves.toStrictEqual({
      status: 'cancelled',
      logs: [],
      output: [],
      stored: {},
    })
  })

  test('aborts a tool that never answers and preserves the reason', async () => {
    const controller = new AbortController()
    const started = Promise.withResolvers<AbortSignal>()
    await using runtime = await Runtime.create({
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
    const result = turn(runtime, { signal: controller.signal, source: 'await tools.gate.hold()' })
    const signal = await started.promise
    controller.abort('stop')
    await expect(result).resolves.toStrictEqual({
      status: 'cancelled',
      logs: [],
      output: [],
      stored: {},
    })
    expect(signal.reason).toBe('stop')
  })

  test('keeps timers beyond one web timer delay from firing early', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    // 3e9 needs two web timers and 2 ** 32 - 1, the largest u32 delay, needs three.
    // A host that passed either delay to one web timer would fire it within the 20 ms wait.
    const result = await turn(runtime, {
      source: `
        const timers = [3e9, 2 ** 32 - 1].map((delay) => setTimeout(() => text('late'), delay))
        await new Promise((resolve) => setTimeout(resolve, 20))
        timers.forEach(clearTimeout)
        text('done')
      `,
    })
    expect(result).toStrictEqual({
      logs: [],
      output: [{ text: 'done', type: 'text' }],
      status: 'ok',
      stored: {},
    })
  })

  test('checks every hop against the grant before the transport sees it', async () => {
    const sent: string[] = []
    // A real transport over a fixed site map. Redirect targets are hand-picked per path.
    const site: Record<string, () => Response> = {
      '/away': () => Response.redirect('https://evil.example.org/steal', 302),
      '/big': () => new Response('x'.repeat((1 << 20) + 1)),
      '/hop': () => new Response(null, { headers: { location: '/price' }, status: 307 }),
      '/loop': () => new Response(null, { headers: { location: '/loop' }, status: 301 }),
      '/price': () => new Response('21'),
    }
    await using runtime = await Runtime.create({
      permissions: { net: ['api.example.org'] },
      tools: [
        javascript({ lib: ['web'] }),
        network({
          async transport(request) {
            sent.push(`${request.url} ${request.redirect} ${request.credentials}`)
            return site[new URL(request.url).pathname]!()
          },
        }),
      ],
    })
    expect(runtime.capabilities.tools).toStrictEqual(['net'])
    const get = (path: string) =>
      runtime.js.exec(`text(await fetch('https://api.example.org${path}').then(
        async (r) => r.status + ':' + (await r.text()).length, (e) => e.cause.message))`)
    // A relative redirect on the granted host is followed. A redirect off it never leaves.
    expect((await get('/hop')).output).toStrictEqual([{ text: '200:2', type: 'text' }])
    expect((await get('/away')).output).toStrictEqual([{ text: 'Denied', type: 'text' }])
    expect((await get('/big')).output).toStrictEqual([{ text: 'Limit', type: 'text' }])
    expect((await get('/loop')).output).toStrictEqual([{ text: 'Denied', type: 'text' }])
    const at = (path: string) => `https://api.example.org${path} manual omit`
    expect(sent).toStrictEqual([
      at('/hop'),
      at('/price'),
      at('/away'),
      at('/big'),
      ...Array.from({ length: 6 }, () => at('/loop')),
    ])
    sent.length = 0
    // The guest fetch checks its own URL, so call the action directly as a guest can.
    const inputs = [
      null,
      { url: 1 },
      { url: 'http://api.example.org/price' },
      { url: 'https://api.example.org:8443/price' },
      { url: 'https://user:secret@api.example.org/price' },
      { url: 'https://sub.api.example.org/price' },
    ]
    const direct = await runtime.js.exec(`
      for (const input of ${JSON.stringify(inputs)})
        text(await tools.net.fetch(input).then(() => 'fetched', (error) => error.message))
    `)
    expect(direct.output).toStrictEqual(inputs.map(() => ({ text: 'Denied', type: 'text' })))
    // A narrower view loses the host or the whole tool. Neither reaches the transport.
    const offline = runtime.scope({ permissions: { net: [] } })
    expect(
      (
        await offline.js.exec(`text(await fetch('https://api.example.org/price')
      .then(() => 'fetched', (e) => e.cause.message))`)
      ).output,
    ).toStrictEqual([{ text: 'Denied', type: 'text' }])
    const plain = runtime.scope({ tools: ['js'] })
    expect(plain.capabilities.tools).toStrictEqual([])
    expect(await plain.js.exec(`await fetch('https://api.example.org/price')`)).toStrictEqual({
      logs: [],
      output: [],
      status: 'denied',
      stored: {},
      tool: 'net.fetch',
    })
    expect(sent).toStrictEqual([])
  })

  test('saves each hop of a named run and never resends a lost reply', async () => {
    const store = memory()
    const sent: string[] = []
    const tools = [
      javascript({ lib: ['web'] }),
      network({
        async transport(request) {
          const path = new URL(request.url).pathname
          sent.push(path)
          // The request left, then the connection dropped: the reply is lost.
          if (path === '/lost') throw new Error('connection reset')
          if (path === '/hop') return Response.redirect('https://api.example.org/price', 302)
          return new Response('21')
        },
      }),
    ]
    const options = { permissions: { net: ['api.example.org'] }, store, tools }
    await using first = await Runtime.create(options)
    const source = `
      text(await (await fetch('https://api.example.org/hop')).text())
      text(await fetch('https://api.example.org/lost').then(() => 'sent', (e) => e.cause.message))`
    const run = async (runtime: Runtime.Runtime, id?: string) =>
      (await runtime.js.exec(source, id === undefined ? {} : { id })).output.map(
        (item) => item.type === 'text' && item.text,
      )
    expect(await run(first, 'job-1')).toStrictEqual(['21', 'Tool failed'])
    expect(sent).toStrictEqual(['/hop', '/price', '/lost'])
    // A rerun replays both saved hops and refuses the one whose reply was lost.
    expect(await run(first, 'job-1')).toStrictEqual(['21', 'Uncertain'])
    expect(sent).toStrictEqual(['/hop', '/price', '/lost'])
    // The receipts live in the store, so a new owner after takeover reads the same ones.
    await using second = await Runtime.restore(options)
    expect(await run(second, 'job-1')).toStrictEqual(['21', 'Uncertain'])
    expect(sent).toStrictEqual(['/hop', '/price', '/lost'])
    // Another name sends again. An unnamed run journals nothing.
    expect(await run(second, 'job-2')).toStrictEqual(['21', 'Tool failed'])
    expect(await run(second)).toStrictEqual(['21', 'Tool failed'])
    expect(sent).toHaveLength(9)
    // The same call position with another URL is a conflict, never a saved reply.
    const other = await second.js.exec(
      `text(await fetch('https://api.example.org/price').then(() => 'sent', (e) => e.cause.message))`,
      { id: 'job-1' },
    )
    expect(other.output).toStrictEqual([{ text: 'Conflict', type: 'text' }])
    expect(sent).toHaveLength(9)
    const unsupported = new Runtime.HostError('unsupported')
    await using volatile = await Runtime.create({ tools })
    // Without a store, the name only starts the run's operation IDs.
    expect((await volatile.js.exec('text(1)', { id: 'job-1' })).output).toStrictEqual([
      { text: '1', type: 'text' },
    ])
    for (const id of ['', 'a\nb', 'x'.repeat(256)])
      await expect(second.js.exec('text(1)', { id })).rejects.toThrow(unsupported)
    await expect(volatile.net.uncertain()).rejects.toThrow(unsupported)
  })

  test('fences the old owner and settles a lost reply only from evidence', async () => {
    const store = memory()
    const sent: string[] = []
    const tools = [
      javascript({ lib: ['web'] }),
      network({
        async transport(request) {
          sent.push(new URL(request.url).pathname)
          throw new Error('connection reset')
        },
      }),
    ]
    const options = { permissions: { net: ['api.example.org'] }, store, tools }
    const run = async (runtime: Runtime.Runtime, id: string) =>
      (
        await runtime.js.exec(
          `text(await fetch('https://api.example.org/lost').then((r) => r.text(), (e) => e.cause.message))`,
          { id },
        )
      ).output
    // The effect ID is the hex SHA-256 of the run name, the fetch call and the hop.
    const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode('job-1\n0\n0'))
    const id = [...new Uint8Array(digest)].map((b) => b.toString(16).padStart(2, '0')).join('')
    await using first = await Runtime.create(options)
    expect(await run(first, 'job-1')).toStrictEqual([{ text: 'Tool failed', type: 'text' }])
    // The live owner may still finish its own claim, so it neither lists nor settles it.
    expect(await first.net.uncertain()).toStrictEqual([])
    await expect(first.net.reconcile(id, null)).rejects.toThrow(new Runtime.HostError('denied'))
    await using second = await Runtime.restore(options)
    // The takeover fences the first owner's receipts together with its files.
    expect(await run(first, 'job-2')).toStrictEqual([{ text: 'OwnershipLost', type: 'text' }])
    await expect(first.fs.writeFile('n', '1')).rejects.toThrow(
      new Runtime.HostError('ownership-lost'),
    )
    expect(await second.net.uncertain()).toStrictEqual([
      { generation: 1, hop: 0, id, run: 'job-1', sequence: 0, url: 'https://api.example.org/lost' },
    ])
    await second.net.reconcile(id, { body: '34', status: 200 })
    await expect(second.net.reconcile(id, null)).rejects.toThrow(
      new Runtime.HostError('already-exists'),
    )
    expect(await run(second, 'job-1')).toStrictEqual([{ text: '34', type: 'text' }])
    expect(sent).toStrictEqual(['/lost'])
  })

  test('stops a run whose report exceeds 16 MiB at an output limit', async () => {
    await using runtime = await Runtime.create({
      tools: [tool({ name: 'gate', actions: { pass: () => null } })],
    })
    // One text of 17 MiB exceeds the 16 MiB report before the driver can count it.
    expect(
      await runtime.js.exec(`await tools.gate.pass(); text('x'.repeat(17 << 20))`),
    ).toStrictEqual({ limit: 'outputBytes', logs: [], output: [], status: 'limited', stored: {} })
  })

  test('draws numbers from random bytes without a number source', async () => {
    // Bytes 1..8 split as little-endian 0x04030201 >>> 5 and 0x08070605 >>> 6, over 2^53.
    await using runtime = await Runtime.create({
      random: { bytes: (n) => Uint8Array.from({ length: n }, (_, i) => (i % 255) + 1) },
    })
    expect(await runtime.js.exec('text(Math.random())')).toStrictEqual({
      logs: [],
      output: [{ text: '0.015670895810106167', type: 'text' }],
      status: 'ok',
      stored: {},
    })
  })

  test('stops a first report past 16 MiB at the same output limit', async () => {
    await using runtime = await Runtime.create()
    const source = `text('x'.repeat(17 << 20))`
    const limited = { limit: 'outputBytes', logs: [], output: [], status: 'limited', stored: {} }
    expect(await runtime.js.exec(source)).toStrictEqual(limited)
    expect(await runtime.js.session.create().exec(source)).toStrictEqual(limited)
  })

  test('keeps the output written before a fuel stop', async () => {
    await using runtime = await Runtime.create()
    expect(
      await runtime.js.exec(`text('a'); await 0; text('b'); for (;;) {}`, {
        limits: { fuel: 50_000 },
      }),
    ).toStrictEqual({
      limit: 'fuel',
      logs: [],
      output: [
        { text: 'a', type: 'text' },
        { text: 'b', type: 'text' },
      ],
      status: 'limited',
      stored: {},
    })
  })

  test('reads a throwing clock or random source as zero', async () => {
    const fail = () => {
      throw new Error('offline')
    }
    await using runtime = await Runtime.create({
      clock: { monotonic: fail, wall: fail },
      random: { bytes: (n) => new Uint8Array(n), number: fail },
    })
    expect(
      await runtime.js.exec('text([Date.now(), performance.now(), Math.random()])'),
    ).toStrictEqual({
      logs: [],
      output: [{ text: '[0,0,0]', type: 'text' }],
      status: 'ok',
      stored: {},
    })
  })

  test('returns the top-level value and leaves it out when JSON omits it', async () => {
    await using runtime = await Runtime.create()
    const ok = { logs: [], output: [], status: 'ok', stored: {} }
    for (const source of [
      'return 42',
      '6 * 7',
      'const n = 6; n * 7',
      'if (yes()) { return 42 }; 1',
    ])
      expect(await runtime.js.exec(`function yes() { return true }\n${source}`)).toStrictEqual({
        ...ok,
        value: 42,
      })
    expect(await runtime.js.exec('return { a: [1, null], f() {}, s: "é" }')).toStrictEqual({
      ...ok,
      value: { a: [1, null], s: 'é' },
    })
    expect(await runtime.js.exec('text(42)')).toStrictEqual({
      ...ok,
      output: [{ text: '42', type: 'text' }],
    })
    for (const source of ['const n = 42', '() => 42', 'Symbol("x")', 'undefined', 'exit(); 42'])
      expect(await runtime.js.exec(source)).toStrictEqual(ok)
    const refused =
      'TypeError: Unable to return the value. Only plain serializable values can be returned.'
    for (const source of ['text(1); 10n', 'const a = {}; a.a = a; return a'])
      expect(await runtime.js.exec(source)).toMatchObject({
        error: { message: refused },
        logs: [],
        status: 'failed',
      })
  })

  test('collects console lines apart from output and joins their arguments', async () => {
    await using runtime = await Runtime.create()
    const result = await runtime.js.exec(`
      console.log('a', 1, { b: [2] }, 'c d')
      text('between')
      console.info(null, undefined, true)
      console.warn()
      console.debug(['x'])
      const error = new Error('boom')
      console.error(error)
      text(error.stack)`)
    // An Error prints its name and message above its frames, as Node's console does.
    const stack = result.output[1]?.type === 'text' ? result.output[1].text : ''
    expect(stack).not.toBe('')
    expect(result).toStrictEqual({
      logs: [
        { level: 'log', text: 'a 1 {"b":[2]} c d' },
        { level: 'info', text: 'null undefined true' },
        { level: 'warn', text: '' },
        { level: 'debug', text: '["x"]' },
        { level: 'error', text: `Error: boom\n${stack.trimEnd()}` },
      ],
      output: [
        { text: 'between', type: 'text' },
        { text: stack, type: 'text' },
      ],
      status: 'ok',
      stored: {},
    })
    // A failed run keeps the lines before the throw.
    expect(await runtime.js.exec('console.log("before"); throw 1')).toMatchObject({
      logs: [{ level: 'log', text: 'before' }],
      status: 'failed',
    })
  })

  test('adds audio and generated images to output and reports notices as events', async () => {
    await using runtime = await Runtime.create()
    const events: CellEvent[] = []
    const result = await runtime.js.exec(
      `audio('data:audio/wav;base64,UklGRg==')
      audio({ type: 'audio', data: 'AAAA', mimeType: 'audio/mpeg' })
      notify({ done: 1 })
      generatedImage({ image_url: 'data:image/png;base64,QQ==', output_hint: 'a cat' })
      content([
        { type: 'text', text: 't' },
        { type: 'audio', data: 'BBBB', mimeType: 'audio/ogg' },
      ])`,
      { onEvent: (event) => events.push(event) },
    )
    const output = [
      { dataUrl: 'data:audio/wav;base64,UklGRg==', type: 'audio' },
      { dataUrl: 'data:audio/mpeg;base64,AAAA', type: 'audio' },
      { dataUrl: 'data:image/png;base64,QQ==', detail: 'high', type: 'image' },
      { text: 'a cat', type: 'text' },
      { text: 't', type: 'text' },
      { dataUrl: 'data:audio/ogg;base64,BBBB', type: 'audio' },
    ]
    expect(result).toStrictEqual({ logs: [], output, status: 'ok', stored: {} })
    expect(events).toStrictEqual([
      output[0],
      output[1],
      { text: '{"done":1}', type: 'notice' },
      ...output.slice(2),
    ])
  })

  test('returns a nested run value, its logs and its audio to the parent', async () => {
    await using runtime = await Runtime.create()
    const child = `console.log("in", 1); audio("data:audio/wav;base64,UklGRg=="); 6 * 7`
    const result = await runtime.js.exec(`
      const child = await tools.js.exec(${JSON.stringify(child)})
      text(JSON.stringify(child))
      return child.value`)
    const receipt = {
      status: 'ok',
      // The guest reads the core's JSON, which names the type first.
      output: [{ type: 'audio', dataUrl: 'data:audio/wav;base64,UklGRg==' }],
      logs: [{ level: 'log', text: 'in 1' }],
      stored: {},
      value: 42,
    }
    expect(result).toStrictEqual({
      logs: [],
      output: [{ text: JSON.stringify(receipt), type: 'text' }],
      status: 'ok',
      stored: {},
      value: 42,
    })
    const none = await runtime.js.exec(`text(JSON.stringify(await tools.js.exec('text(1)')))`)
    expect(none.output).toStrictEqual([
      {
        text: '{"status":"ok","output":[{"type":"text","text":"1"}],"logs":[],"stored":{}}',
        type: 'text',
      },
    ])
  })

  test('charges logs, notices and the final value to the output budget', async () => {
    await using runtime = await Runtime.create({
      tools: [tool({ name: 'gate', actions: { pass: () => null } })],
    })
    // Two reports fill 16 MiB less 12 bytes, so a 12-byte tail fits and a 13-byte one stops.
    const fill = (tail: string) => `text('x'.repeat(8 << 20))
      await tools.gate.pass()
      text('x'.repeat((8 << 20) - 12))
      ${tail}`
    const lengths = (result: Runtime.Result) => ({
      ...result,
      output: result.output.map((item) => (item.type === 'text' ? item.text.length : 0)),
    })
    const output = [8 << 20, (8 << 20) - 12]
    const ok = { logs: [], output, status: 'ok', stored: {} }
    const limited = { limit: 'outputBytes', logs: [], output, status: 'limited', stored: {} }
    const cases = [
      ["return 'abcdefghij'", { ...ok, value: 'abcdefghij' }],
      ["return 'abcdefghijk'", limited],
      ["console.log('abcdefghijkl')", { ...ok, logs: [{ level: 'log', text: 'abcdefghijkl' }] }],
      ["console.log('abcdefghijklm')", limited],
      ["notify('abcdefghijkl')", ok],
      ["notify('abcdefghijklm')", limited],
    ] as const
    for (const [tail, expected] of cases) {
      expect(lengths(await runtime.js.exec(fill(tail)))).toStrictEqual(expected)
      // A manual cell's loop charges the same payloads.
      const cell = runtime.js.spawn(fill(tail))
      for await (const state of cell) throw new Error(`Unexpected ${state.status}`)
      expect(lengths(cell.result!)).toStrictEqual(expected)
    }
  }, 60_000)
})

describe('sessions', () => {
  test('narrows nested tools for one turn without replay on restore', async () => {
    let calls = 0
    const rates = tool({ actions: { base: () => ++calls }, name: 'rates' })
    const market = tool({
      actions: { price: (_, context) => context.runtime.rates!.base!() },
      name: 'market',
    })
    await using runtime = await Runtime.create({ tools: [market, rates] })
    const session = runtime.js.session.create()
    const source = `text(await tools.market.price().catch(e => e.message))`
    const snapshot = (() => {
      try {
        const cell = session.spawn(source)
        expect(cell.state.status).toBe('waiting')
        return cell.snapshot()
      } finally {
        session.close()
      }
    })()
    const restored = runtime.js.session.restore({ snapshot })
    try {
      expect(restored.current?.state.events).toStrictEqual([])
      await expect(restored.exec(source)).rejects.toThrow('busy')
      expect(restored.current?.resolve({ id: 1, value: 42 })).toStrictEqual({
        events: [{ text: '42', type: 'text' }],
        pending: [],
        status: 'ok',
      })
      expect(calls).toBe(0)
      await expect(restored.exec(source, { tools: ['missing'] })).rejects.toMatchObject({
        code: 'denied',
      })
      await expect(restored.exec(source, { tools: ['market'] })).rejects.toMatchObject({
        code: 'denied',
      })
      const cases = [
        { tools: ['js', 'market'], text: 'Tool failed' },
        { tools: ['js', 'rates'], text: 'Unknown tool: market.price' },
        { tools: ['js', 'market', 'rates'], text: '1' },
        { text: '2' },
      ]
      for (const entry of cases) {
        const { text, ...options } = entry
        expect(await restored.exec(source, { ...options })).toStrictEqual({
          logs: [],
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
    await using runtime = await Runtime.create({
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
    const session = runtime.js.session.create()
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
        await session.exec('text(await tools.market.price(42))', {
          onEvent: (event) => log.push(`turn:${event.type}`),
        }),
      ).toStrictEqual({
        logs: [],
        output: [{ text: '42', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      session.removeEventListener('event', first)
      const detach = session.addEventListener('event', first)
      stop()
      await session.exec('store("x", 1)')
      detach()
      detach()
      stopText()
      await session.exec('text(2)')
      const restored = runtime.js.session.restore({ snapshot: session.snapshot() })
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

  test('delivers audio, logs and notices to listeners and returns each turn value', async () => {
    await using runtime = await Runtime.create()
    const session = runtime.js.session.create()
    const seen: string[] = []
    session.on('audio', (event) => seen.push(`audio:${event.dataUrl}`))
    session.on('log', (event) => seen.push(`log:${event.level}:${event.text}`))
    session.on('notice', (event) => seen.push(`notice:${event.text}`))
    session.on('event', (event) => seen.push(event.type))
    try {
      expect(
        await session.exec(`let n = 41
          console.info('a', { b: [1] })
          notify('half')
          audio({ audio_url: 'data:audio/wav;base64,UklGRg==' })
          text('c')`),
      ).toStrictEqual({
        logs: [{ level: 'info', text: 'a {"b":[1]}' }],
        output: [
          { dataUrl: 'data:audio/wav;base64,UklGRg==', type: 'audio' },
          { text: 'c', type: 'text' },
        ],
        status: 'ok',
        stored: {},
      })
      expect(seen).toStrictEqual([
        'log:info:a {"b":[1]}',
        'log',
        'notice:half',
        'notice',
        'audio:data:audio/wav;base64,UklGRg==',
        'audio',
        'text',
      ])
      expect(await session.exec('n + 1')).toStrictEqual({
        logs: [],
        output: [],
        status: 'ok',
        stored: {},
        value: 42,
      })
    } finally {
      session.close()
    }
  })

  test('keeps a closure and storage across languages, waits and idle checkpoints', async () => {
    await using runtime = await Runtime.create({
      tools: [
        javascript({ typescript: true }),
        tool({ actions: { add: (n: number) => n + 1 }, name: 'math' }),
      ],
    })
    const session = runtime.js.session.create({ allTools: ['math.add'], stored: { seed: 40 } })
    const events: string[] = []
    const snapshot = (() => {
      try {
        const setup = session.spawn(`let n: number = load('seed'); globalThis.next = () => ++n`)
        expect(setup.state).toStrictEqual({ events: [], pending: [], status: 'ok' })
        setup.close()
        expect(session.current).toBeUndefined()
        return session.snapshot()
      } finally {
        session.close()
      }
    })()
    const restored = runtime.js.session.restore({ snapshot })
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
      ).toStrictEqual({
        logs: [],
        output: [{ text: '42', type: 'text' }],
        status: 'ok',
        stored: { x: 42 },
      })
      expect(events).toStrictEqual(['tool', 'store', 'text'])
      expect(await restored.exec(`text([next(),load('x'),String(next)])`)).toStrictEqual({
        logs: [],
        output: [{ text: '[42,42,"() => ++n"]', type: 'text' }],
        status: 'ok',
        stored: {},
      })
    } finally {
      restored.close()
    }
  })

  test('restores outstanding work without replay and retires old handles', async () => {
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const session = runtime.js.session.create()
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
    expect(() => runtime.js.restore({ snapshot })).toThrow('snapshot')
    const restored = runtime.js.session.restore({ snapshot })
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
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const session = runtime.js.session.create()
    const source = 'for(let i=0;i<10000;i++){} text(5)'
    const cell = session.spawn(source, { limits: { slice: 500 } })
    const snapshot = session.snapshot()
    session.close()
    expect(() => cell.proceed()).toThrow('closed')
    const restored = runtime.js.session.restore({ snapshot })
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
    await using runtime = await Runtime.create({ tools: [javascript()] })
    const session = runtime.js.session.create()
    const source = 'text(globalThis.x)'
    try {
      await session.exec('globalThis.x = 3')
      for (const bad of ['const =', 'throw new Error("bad")']) {
        expect((await session.exec(bad)).status).toBe('failed')
        expect(await session.exec(source)).toStrictEqual({
          logs: [],
          output: [{ text: '3', type: 'text' }],
          status: 'ok',
          stored: {},
        })
      }
      const snapshot = session.snapshot()
      expect(await session.exec('for(;;){}', { limits: { maxChecks: 1 } })).toStrictEqual({
        status: 'limited',
        limit: 'fuel',
        logs: [],
        output: [],
        stored: {},
      })
      expect(() => session.snapshot()).toThrow()
      expect(() => session.spawn(source)).toThrow()
      const restored = runtime.js.session.restore({ snapshot })
      try {
        expect(await restored.exec(source)).toStrictEqual({
          logs: [],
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
    await using runtime = await Runtime.create({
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
    const session = runtime.js.session.create({ limits: { slice: 500 } })
    try {
      const source = 'await tools.gate.hold()'
      const result = session.exec(source, { signal: controller.signal })
      await expect(result).resolves.toStrictEqual({
        status: 'cancelled',
        logs: [],
        output: [],
        stored: {},
      })
      expect(() => session.spawn(source)).toThrow(
        expect.objectContaining({ code: 'session-unavailable' }),
      )
    } finally {
      session.close()
    }
  })

  test('caps resources and tools and blocks reentry through a synchronous provider', async () => {
    const source = 'text(Date.now())'
    const wall = () => {
      expect(() => runtime.js.spawn('')).toThrow('busy')
      expect(() => session.close()).toThrow('busy')
      return 77
    }
    await using runtime = await Runtime.create({
      clock: { monotonic: () => 1, wall },
      tools: [javascript({ lib: ['web'], limits: { maxChecks: 100 } })],
    })
    const session = runtime.js.session.create({ limits: { maxChecks: 50 } })
    try {
      const limits = { memoryBytes: 1 << 20, maxChecks: 30 }
      expect(() => session.spawn(source, { limits })).toThrow('policy')
      // @ts-expect-error A turn cannot register handlers.
      await expect(session.exec(source, { tools: { add: () => 1 } })).rejects.toMatchObject({
        code: 'invalid-json',
      })
      expect(await session.exec(source)).toStrictEqual({
        logs: [],
        output: [{ text: '77', type: 'text' }],
        status: 'ok',
        stored: {},
      })
      session.snapshot()
    } finally {
      session.close()
    }
  })
})

describe('zembed:cell', () => {
  test('attaches immutable context to one cell or session and hides it from children', async () => {
    await using runtime = await Runtime.create()
    const read = `import * as cell from 'zembed:cell'
      text([cell.context.root, Object.isFrozen(cell.context.tags), Object.keys(cell)])`
    const cell = runtime.js.spawn(read, { context: { root: '/', tags: ['a'] } })
    expect(cell.state.events).toStrictEqual([
      { text: '["/",true,["context","emit","bytes"]]', type: 'text' },
    ])
    cell.close()

    const session = runtime.js.session.create({ context: { n: 21 } })
    try {
      // Turns share one realm, so a second static import would redeclare the binding.
      await session.exec(`globalThis.first = (await import('zembed:cell')).context`)
      const turn = await session.exec(`import * as cell from 'zembed:cell'
        const child = await tools.js.exec(
          "import * as cell from 'zembed:cell'; text(String(cell.context))")
        text([cell.context === first, cell.context.n * 2, child.output[0].text])`)
      expect(turn.output).toStrictEqual([{ text: '[true,42,"undefined"]', type: 'text' }])
    } finally {
      session.close()
    }

    // The serialized context may fill 1 MiB, quotes included, and no more.
    const length = `import * as cell from 'zembed:cell'; text(cell.context.length)`
    const full = runtime.js.spawn(length, { context: 'x'.repeat((1 << 20) - 2) })
    expect(full.state.events).toStrictEqual([{ text: String((1 << 20) - 2), type: 'text' }])
    full.close()
    expect(() => runtime.js.spawn(length, { context: 'x'.repeat((1 << 20) - 1) })).toThrow(
      expect.objectContaining({ code: 'limit' }),
    )
    // @ts-expect-error A function is not JSON.
    expect(() => runtime.js.spawn(length, { context: () => 1 })).toThrow(
      expect.objectContaining({ code: 'invalid-json' }),
    )
  })

  test('passes context and bytes to a guest child and forwards its messages', async () => {
    await using runtime = await Runtime.create()
    const session = runtime.js.session.create()
    const seen: string[] = []
    session.on('message', (event) => seen.push(`${event.name}:${JSON.stringify(event.data)}`))
    try {
      const turn = await session.exec(`import * as cell from 'zembed:cell'
        cell.emit('before')
        const data = new Uint8Array([0, 255, 7])
        const child = await tools.js.exec(\`import * as cell from 'zembed:cell'
          const taken = Array.from(cell.bytes.take('data'))
          let again = 'taken'
          try { cell.bytes.take('data') } catch { again = 'refused' }
          cell.emit('child', [cell.context, taken, again])
          text('c')\`, { bytes: { data }, context: { k: [1] } })
        let invalid = 'accepted'
        try { tools.js.exec('', { bytes: { data: [1] } }) } catch (error) { invalid = error.name }
        cell.emit('after', [child.output[0].text, Array.from(data), invalid])`)
      expect(turn.output).toStrictEqual([])
      expect(seen).toStrictEqual([
        'before:null',
        'child:[{"k":[1]},[0,255,7],"refused"]',
        'after:["c",[0,255,7],"TypeError"]',
      ])
    } finally {
      session.close()
    }
  })

  test('delivers ordered messages as events and keeps them out of the result', async () => {
    await using runtime = await Runtime.create()
    const session = runtime.js.session.create()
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
        logs: [],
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
    const fresh = await runtime.js.exec(
      `import * as cell from 'zembed:cell'; cell.emit('done', cell.context); text('ok')`,
      { context: [1], onEvent: (event) => events.push(event.type) },
    )
    expect(fresh.output).toStrictEqual([{ text: 'ok', type: 'text' }])
    expect(events).toStrictEqual(['message', 'text'])
    await expect(
      runtime.js.exec('text(1)', { context: 'x'.repeat(1 << 20) }),
    ).rejects.toMatchObject({ code: 'limit' })
    // @ts-expect-error The hook must be a function.
    await expect(runtime.js.exec('text(1)', { onEvent: 1 })).rejects.toThrow('unsupported')
  })

  test('hands each byte handle to one cell once', async () => {
    await using runtime = await Runtime.create()
    const take = `import * as cell from 'zembed:cell'
      const first = await tools.wait().then(() => cell.bytes.take('input'))
      let again
      try { cell.bytes.take('input') } catch (error) { again = error.message }
      text([Array.from(first), again])`
    const owner = runtime.js.spawn(take, { bytes: { input: new Uint8Array([4, 2]) } })
    // Another cell holds its own handles, so the owner's input is out of its reach.
    const other = runtime.js.spawn(take)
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
    const session = runtime.js.session.create({ bytes: { input: new Uint8Array([9]) } })
    try {
      const turn = await session.exec(`import * as cell from 'zembed:cell'
        const child = await tools.js.exec(
          "import * as cell from 'zembed:cell'; cell.bytes.take('input')")
        text([child.status, Array.from(cell.bytes.take('input'))])`)
      expect(turn.output).toStrictEqual([{ text: '["failed",[9]]', type: 'text' }])
    } finally {
      session.close()
    }

    // Names and bytes together may fill 8 MiB, and a cell takes at most 256 handles.
    const size = `import * as cell from 'zembed:cell'; text(cell.bytes.take('x').length)`
    const full = runtime.js.spawn(size, { bytes: { x: new Uint8Array((8 << 20) - 1) } })
    expect(full.state.events).toStrictEqual([{ text: String((8 << 20) - 1), type: 'text' }])
    full.close()
    expect(() => runtime.js.spawn(size, { bytes: { x: new Uint8Array(8 << 20) } })).toThrow(
      expect.objectContaining({ code: 'limit' }),
    )
    const many = Object.fromEntries(Array.from({ length: 257 }, (_, i) => [i, new Uint8Array()]))
    expect(() => runtime.js.spawn(size, { bytes: many })).toThrow(
      expect.objectContaining({ code: 'limit' }),
    )
    // @ts-expect-error Handles hold bytes, not numbers.
    expect(() => runtime.js.spawn(size, { bytes: { x: [1] } })).toThrow(
      expect.objectContaining({ code: 'invalid-json' }),
    )
  })
})
