/** Drive installed interpreters through their owner and narrower views. @module */
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { command, fs, javascript, python, sh } from 'zembed/programs'

const net = { hosts: [], methods: [] }

describe('create', () => {
  test('registers the shell explicitly after JavaScript regardless of input order', async () => {
    await using owner = await Os.create({ programs: [sh(), javascript(), fs()] })
    expect(owner.capabilities).toStrictEqual({
      commands: expect.arrayContaining(['cat', 'sort', 'tee']),
      hostTools: [],
      languages: ['js', 'sh'],
      net,
    })
    expect(owner.scope({ programs: ['sh'] }).capabilities).toStrictEqual({
      commands: [],
      hostTools: [],
      languages: ['sh'],
      net,
    })
  })

  test('fills missing programs without granting guest tools or widening views', async () => {
    await using full = await Os.create()
    await using defaults = await Os.create({ programs: [] })
    await using disk = await Os.create({ programs: [fs()] })
    for (const os of [full, defaults, disk]) {
      expect('py' in os).toBe(false)
      expect('sh' in os).toBe(false)
      expect(os.capabilities).toStrictEqual({ hostTools: [], languages: ['js'], net })
      await os.fs.writeText({ path: 'x', text: 'private' })
      expect((await os.fs.readText({ path: 'x' })).text).toBe('private')
      expect(await os.js.exec({ source: 'text(typeof globalThis.fs)' })).toStrictEqual({
        code: 0,
        output: [{ text: 'undefined', type: 'text' }],
        status: 'exited',
      })
      const disabled = os.scope({ programs: [] })
      await expect(disabled.fs.readFile({ path: 'x' })).rejects.toThrow(new Os.HostError('denied'))
      expect(() => disabled.scope({ programs: ['fs'] })).toThrow(new Os.HostError('denied'))
    }
    await using empty = await Lite.create()
    expect('fs' in empty).toBe(false)
    expect('js' in empty).toBe(false)
    expect(() => empty.scope({ programs: ['js'] })).toThrow(new Os.HostError('denied'))
    await using js = await Lite.create({ programs: [javascript()] })
    expect('fs' in js).toBe(false)
    expect((await js.js.exec({ source: 'text(42)' })).status).toBe('exited')
  })

  test('registration grants the named tool and nothing else', async () => {
    const os = await Os.create({ programs: [javascript({ tools: { price: () => 21 } })] })
    try {
      await os.fs.writeText({ path: 'price', text: '21' })
      expect(os.capabilities).toStrictEqual({ hostTools: ['price'], languages: ['js'], net })
      expect(await os.js.exec({ source: 'text(await tools.price())' })).toStrictEqual({
        code: 0,
        output: [{ text: '21', type: 'text' }],
        status: 'exited',
      })
      expect(await os.js.exec({ source: 'await tools.other()' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      expect(() => os.scope({ tools: ['other'] })).toThrow(new Os.HostError('denied'))
    } finally {
      await os.close()
    }
  })

  test('rejects duplicate programs and unsupported options', async () => {
    // @ts-expect-error Untyped callers can request duplicate interpreters.
    await expect(Os.create({ programs: [javascript(), javascript()] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    // @ts-expect-error The host cannot add a filesystem to a fresh run.
    await expect(Os.create({ mounts: {}, programs: [javascript()] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    // @ts-expect-error The program cannot grant itself host files.
    expect(() => javascript({ mounts: {} })).toThrow(new Os.HostError('unsupported'))
    await expect(
      // @ts-expect-error File permissions require the filesystem in lite.
      Lite.create({ permissions: { read: [] }, programs: [javascript()] }),
    ).rejects.toThrow(new Os.HostError('unsupported'))
    await expect(Os.create({ programs: [javascript({ tools: { '': () => 1 } })] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
  })
})

describe('py.exec', () => {
  test('shares scoped files with the shell but keeps jobs and forks separate', async () => {
    const job = command({ name: 'job', run: () => ({ code: 0, type: 'exit' }) })
    const denied = new Os.HostError('denied')
    await expect(Lite.create({ programs: [python(), { ...job, name: 'py' }] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    await using os = await Lite.create({
      files: { '/work/other': 'private', '/work/sub/log': '' },
      programs: [python(), fs(), sh(), job],
    })
    const view = os.scope({
      cwd: '/work/sub',
      permissions: { read: ['/work/sub'], write: ['/work/sub'] },
      programs: ['fs', 'py', 'sh', 'cat', 'printf'],
    })
    expect(() => view.command.spawn({ name: 'job' })).toThrow(denied)
    expect(() => view.scope({ programs: ['job'] })).toThrow(denied)
    expect(await view.py.exec({ source: "open('log', 'w').write('A')" })).toStrictEqual({
      code: 0,
      stderr: '',
      stdout: '',
    })
    await using branch = await os.fork()
    expect(branch.capabilities).toStrictEqual({ hostTools: [], languages: [], net })
    for (const name of ['py', 'sh', 'command']) expect(name in branch).toBe(false)
    expect(() => branch.scope({ programs: ['py'] })).toThrow(denied)
    expect(await view.sh.exec({ source: 'cat log; printf B >> log' })).toStrictEqual({
      exitCode: 0,
      stderr: new Uint8Array(),
      stdout: new Uint8Array([65]),
    })
    const argv = ['python3', '-c', "print(open('log').read())"]
    expect(await view.py.command({ argv })).toStrictEqual({ code: 0, stderr: '', stdout: 'AB\n' })
    expect((await branch.fs.readText({ path: 'sub/log' })).text).toBe('A')
    await expect(view.sh.exec({ source: 'cat /work/other' })).rejects.toThrow(denied)
    const source = "open('/work/other', 'w').write('C')"
    expect(await view.py.exec({ source })).toStrictEqual({
      code: 1,
      stderr: 'PermissionError\n',
      stdout: '',
    })
    expect((await os.fs.readText({ path: 'other' })).text).toBe('private')
  })

  test('registration grants no host authority and scopes cannot restore Python', async () => {
    // @ts-expect-error The interpreter accepts no host callbacks.
    expect(() => python({ tools: {} })).toThrow(new Os.HostError('unsupported'))
    await using os = await Lite.create({ programs: [python()] })
    expect(os.capabilities).toStrictEqual({ hostTools: [], languages: ['py'], net })
    expect('fs' in os).toBe(false)
    const source = `try:
    print(open('package.json').read())
except PermissionError:
    print('denied')`
    expect(await os.py.exec({ source })).toStrictEqual({ code: 0, stderr: '', stdout: 'denied\n' })
    const disabled = os.scope({ programs: [] })
    expect(() => disabled.scope({ programs: ['py'] })).toThrow(new Os.HostError('denied'))
    await expect(disabled.py.exec({ source })).rejects.toThrow(new Os.HostError('denied'))
    await os.close()
    await expect(os.py.exec({ source })).rejects.toThrow(new Os.HostError('closed'))
  })

  test('resumes private reads, writes and appends once under the current grants', async () => {
    await using os = await Os.create({
      files: { '/work/sub/in': '21', '/work/sub/out': 'old' },
      programs: [python()],
    })
    expect(os.capabilities).toStrictEqual({ hostTools: [], languages: ['js', 'py'], net })
    const view = os.scope({
      cwd: '/work/sub',
      permissions: { read: ['/work/sub/in'], write: ['/work/sub/out'] },
      programs: ['fs', 'py'],
    })
    expect(view.capabilities).toStrictEqual({ hostTools: [], languages: ['py'], net })
    const source = `open('out', 'w').write(open('in').read())
open('out', 'a').write('!')
try:
    print(open('out').read())
except PermissionError:
    print('no read')
try:
    open('in', 'w').write('unsafe')
except PermissionError:
    print('no write')`
    expect(await view.py.exec({ source })).toStrictEqual({
      code: 0,
      stderr: '',
      stdout: 'no read\nno write\n',
    })
    expect((await os.fs.readText({ path: 'sub/out' })).text).toBe('21!')
    expect((await os.fs.readText({ path: 'sub/in' })).text).toBe('21')
    const bare = view.scope({ programs: ['py'] })
    await expect(bare.js.exec({ source: 'text(1)' })).rejects.toThrow(new Os.HostError('denied'))
    expect(await bare.py.exec({ source: "open('in').read()" })).toStrictEqual({
      code: 1,
      stderr: 'PermissionError\n',
      stdout: '',
    })
  })
})

describe('py.command', () => {
  test('both aliases preserve argv, stdin, diagnostics and nonzero exit codes', async () => {
    await using os = await Lite.create({ programs: [python()] })
    const source = `import sys
print(sys.argv[1])
print(input(), file=sys.stderr)
sys.exit(7)`
    const stdin = 'diagnostic\n'
    const expected = { code: 7, stderr: 'diagnostic\n', stdout: 'two words\n' }
    const args = ['two words']
    expect(await os.py.exec({ args, source, stdin })).toStrictEqual(expected)
    for (const name of ['python', 'python3']) {
      const argv = [name, '-c', source, ...args]
      expect(await os.py.command({ argv, stdin })).toStrictEqual(expected)
    }
  })

  test('optional packages apply to one invocation only', async () => {
    await using os = await Lite.create({ programs: [fs(), python()] })
    const source = 'import numpy\nprint(numpy.dot([2, 5], [6, 6]))'
    const argv = ['python', '-c', source]
    const packages = ['numpy']
    const expected = { code: 0, stderr: '', stdout: '42\n' }
    expect(await os.py.exec({ packages, source })).toStrictEqual(expected)
    expect(await os.py.command({ argv, packages })).toStrictEqual(expected)
    expect(await os.py.exec({ source })).toStrictEqual({
      code: 1,
      stderr: 'ModuleNotFoundError\n',
      stdout: '',
    })
  })

  test('refuses host lookup, expanded fuel and oversized UTF-8 frames', async () => {
    await using os = await Lite.create({ programs: [python()] })
    const small = os.scope({ limits: { memoryBytes: (5 << 20) - 1 } })
    await expect(small.py.exec({ source: 'print(42)' })).rejects.toThrow(new Os.HostError('limit'))
    const exact = os.scope({ limits: { memoryBytes: 5 << 20 } })
    expect(await exact.py.exec({ source: 'print(42)' })).toStrictEqual({
      code: 0,
      stderr: '',
      stdout: '42\n',
    })
    const view = os.scope({ limits: { fuel: 100 } })
    await expect(view.py.command({ argv: ['/usr/bin/python'] })).rejects.toThrow(
      new Os.HostError('unsupported'),
    )
    await expect(view.py.command({ argv: ['python'], fuel: 101 })).rejects.toThrow(
      new Os.HostError('limit'),
    )
    expect(await view.py.exec({ source: 'print(42)', fuel: 1 })).toStrictEqual({
      code: 1,
      stderr: 'LimitExceeded\n',
      stdout: '',
    })
    await expect(view.py.exec({ source: 'é'.repeat(131072) })).rejects.toThrow(
      new Os.HostError('limit'),
    )
  })
})

describe('scope', () => {
  test('captures registration and checks a whole batch before dispatch', async () => {
    const grants = ['price']
    const calls: number[] = []
    const tools = {
      price: () => {
        calls.push(21)
        return 21
      },
    }
    const owner = Os.create({ programs: [javascript({ tools })] })
    tools.price = () => 99
    const os = await owner
    try {
      const view = os.scope({ tools: grants })
      grants.length = 0
      expect('close' in view).toBe(false)
      expect(view.capabilities).toStrictEqual({ hostTools: ['price'], languages: ['js'], net })
      expect(await view.js.exec({ source: 'text(2 * await tools.price())' })).toStrictEqual({
        code: 0,
        output: [{ text: '42', type: 'text' }],
        status: 'exited',
      })
      const bare = view.scope({ tools: [] })
      expect(bare.capabilities).toStrictEqual({ hostTools: [], languages: ['js'], net })
      expect(await bare.js.exec({ source: 'await tools.price()' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      expect(
        await view.js.exec({ source: 'await Promise.all([tools.price(),tools.hidden()])' }),
      ).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      const source = 'await tools.price()'
      await expect(bare.js.exec({ source, tools: ['price'] })).rejects.toThrow(
        new Os.HostError('denied'),
      )
      expect(await view.js.exec({ source, tools: [] })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
      const disabled = view.scope({ programs: [] })
      expect(disabled.capabilities).toStrictEqual({ hostTools: ['price'], languages: [], net })
      expect(() => disabled.scope({ programs: ['js'] })).toThrow(new Os.HostError('denied'))
      expect(() => view.scope({ programs: ['js', 'js'] })).toThrow(new Os.HostError('unsupported'))
      await expect(view.js.exec({ programs: [], source })).rejects.toThrow(
        new Os.HostError('denied'),
      )
      await expect(disabled.js.exec({ source })).rejects.toThrow(new Os.HostError('denied'))
      // @ts-expect-error Reject unserved options before dispatch.
      await expect(view.js.exec({ command: 'js', source: 'await tools.price()' })).rejects.toThrow(
        new Os.HostError('unsupported'),
      )
      expect(calls).toStrictEqual([21])
    } finally {
      await os.close()
    }
  })
})

describe('exec', () => {
  test('checks pending calls before dispatch and keeps prior output', async () => {
    let count = 0
    const os = await Os.create({
      programs: [javascript({ tools: { next: () => ++count } })],
    })
    try {
      expect(
        await os.js.exec({
          source: `text(1);await Promise.all(Array.from({length:257},()=>tools.next()))`,
        }),
      ).toStrictEqual({
        limit: 'operations',
        output: [{ text: '1', type: 'text' }],
        status: 'limited',
      })
      expect(
        await os.js.exec({
          source: `text(Math.max(...await Promise.all(Array.from({length:256},()=>tools.next()))))`,
        }),
      ).toStrictEqual({ code: 0, output: [{ text: '256', type: 'text' }], status: 'exited' })
    } finally {
      await os.close()
    }
  })

  test('each run starts with fresh globals, zero clocks and the same seed', async () => {
    const os = await Os.create({ programs: [javascript()] })
    try {
      const source =
        'text([typeof x,Date.now(),performance.now(),performance.timeOrigin]);text(Math.random());globalThis.x=1'
      const first = await os.js.exec({ source })
      expect(first.output[0]).toStrictEqual({ text: '["undefined",0,0,0]', type: 'text' })
      expect(await os.js.exec({ source })).toStrictEqual(first)
      expect(await os.js.exec({ source: 'await new Promise(r=>setTimeout(r,1))' })).toStrictEqual({
        output: [],
        reason: 'permission-denied',
        status: 'failed',
      })
    } finally {
      await os.close()
    }
  })

  test('only sessions and manual cells inherit the registered clock', async () => {
    await using os = await Os.create({
      programs: [
        javascript({
          lib: ['node'],
          sandbox: { clock: { monotonic: () => 22, wall: () => 111 } },
        }),
      ],
    })
    const source = 'text([Date.now(),performance.now()])'
    expect(await os.js.exec({ source })).toStrictEqual({
      code: 0,
      output: [{ text: '[0,0]', type: 'text' }],
      status: 'exited',
    })
    const session = os.js.session.create()
    const cell = os.js.spawn({ source })
    const output = [{ text: '[111,22]', type: 'text' }]
    expect(cell.state.events).toStrictEqual(output)
    expect(await session.exec({ source })).toStrictEqual({ output, status: 'done', stored: {} })
  })

  test('never rounds a cell budget up or down to unlimited', async () => {
    await using small = await Os.create({ limits: { fuel: 19_999 }, programs: [javascript()] })
    const source = 'text(42)'
    expect((await small.js.exec({ source })).status).toBe('exited')
    expect(() => small.js.spawn({ source })).toThrow(new Os.HostError('limit'))
    expect(() => small.js.session.create()).toThrow(new Os.HostError('limit'))

    await using os = await Os.create({ limits: { fuel: 20_000 }, programs: [javascript()] })
    expect(os.js.spawn({ source }).state.status).toBe('done')
    expect(() => os.js.session.create({ limits: { maxChecks: 2 } })).toThrow('policy')
  })

  test('distinguishes guest exceptions from real fuel and heap limits', async () => {
    const os = await Os.create({ limits: { fuel: 100_000 }, programs: [javascript()] })
    try {
      const view = os.scope({ limits: { memoryBytes: 2 << 20 } })
      for (const limits of [
        { fuel: 0 },
        { fuel: 100_001 },
        { memoryBytes: (2 << 20) - 1 },
        { memoryBytes: (2 << 20) + 1 },
      ])
        await expect(view.js.exec({ limits, source: 'text(1)' })).rejects.toThrow(
          new Os.HostError('limit'),
        )
      for (const source of [
        "throw 'the cell ran past its step budget'",
        "throw new InternalError('out of memory')",
      ])
        expect(await view.js.exec({ source })).toStrictEqual({
          output: [],
          reason: 'guest',
          status: 'failed',
        })
      for (const fuel of [1, 21_000])
        expect(await view.js.exec({ limits: { fuel }, source: 'for(;;){}' })).toStrictEqual({
          limit: 'fuel',
          output: [],
          status: 'limited',
        })
      expect(
        await view.js.exec({ source: 'let a=[];for(;;)a.push(new Array(1000).fill(100))' }),
      ).toStrictEqual({ limit: 'memoryBytes', output: [], status: 'limited' })
    } finally {
      await os.close()
    }
  })
})

describe('close', () => {
  test('owner disposal invalidates sessions and suspended cells, even through saved methods', async () => {
    const os = await Os.create({ programs: [javascript()] })
    const { spawn, session } = os.js
    const cell = spawn({ source: 'await tools.wait()' })
    const realm = session.create()
    const turn = realm.spawn({ source: 'await tools.wait()' })
    expect(cell.state.status).toBe('waiting')
    expect(turn.state.status).toBe('waiting')
    expect('session' in os.scope({}).js).toBe(false)
    await os.close()
    expect(() => spawn({ source: '' })).toThrow('closed')
    expect(() => session.create()).toThrow('closed')
    expect(() => cell.snapshot()).toThrow('closed')
    expect(() => turn.resolve({ id: 1, value: 42 })).toThrow('closed')
    expect(() => realm.spawn({ source: '' })).toThrow('closed')
  })

  test('await using revokes a view when its owner leaves scope', async () => {
    async function openView() {
      await using os = await Os.create({ programs: [javascript()] })
      return os.scope({})
    }

    const view = await openView()
    expect(Symbol.asyncDispose in view).toBe(false)
    await expect(view.js.exec({ source: 'text(1)' })).rejects.toThrow(new Os.HostError('closed'))
  })

  test('cancel interrupts one wait, close interrupts the other and revokes all views', async () => {
    const started = Promise.withResolvers<void>()
    const signals: AbortSignal[] = []
    const os = await Os.create({
      programs: [
        javascript({
          tools: {
            hold: (_, options) => {
              signals.push(options.signal)
              if (signals.length === 2) started.resolve()
              return new Promise<null>((resolve) =>
                options.signal.addEventListener('abort', () => resolve(null)),
              )
            },
          },
        }),
      ],
    })
    const view = os.scope({})
    const controller = new AbortController()
    try {
      const one = view.js.exec({ signal: controller.signal, source: 'await tools.hold()' })
      const two = os.js.exec({ source: 'await tools.hold()' })
      await started.promise
      controller.abort()
      expect(await one).toStrictEqual({ output: [], status: 'cancelled' })
      expect(signals.map((signal) => signal.aborted)).toStrictEqual([true, false])
      await os.close()
      expect(await two).toStrictEqual({ output: [], status: 'cancelled' })
      expect(signals.map((signal) => signal.aborted)).toStrictEqual([true, true])
      await expect(view.js.exec({ source: '' })).rejects.toThrow(new Os.HostError('closed'))
      expect(() => view.scope({})).toThrow(new Os.HostError('closed'))
    } finally {
      await os.close()
    }
  })
})
