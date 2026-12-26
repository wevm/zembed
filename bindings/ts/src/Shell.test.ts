/**
 * Run shell scripts on the private files through the owner and narrower views.
 * @module
 */
import { Runtime, type Shell } from 'zembed'
import { Runtime as Lite } from 'zembed/lite'
import { fs, javascript, python, sh, tool } from 'zembed/tools'

describe('spawn', () => {
  test('pipes the registered quote into a pending command exactly once across restore', async () => {
    const quotes: string[] = []
    await using box = await Runtime.create({
      tools: [
        sh(),
        tool({
          name: 'freight',
          actions: {
            quote: (city: string) => {
              quotes.push(city)
              return 7
            },
          },
        }),
      ],
    })
    const order = box.sh.spawn('freight.quote Lisbon | approve || echo held')
    const wait = await order.next()
    expect(wait?.pending).toMatchObject([
      { name: 'sh.command', input: { argv: ['approve'], stdin: '7\n' } },
    ])
    const checkpoint = await order.checkpoint()
    order.close()

    const resumed = box.sh.restore({ checkpoint })
    resumed.resolve({ id: wait!.pending[0]!.id, value: { status: 1 } })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: 'held\n' })
    expect(quotes).toStrictEqual(['Lisbon'])
    resumed.close()
  })

  test('sends a listed command to the host though the runtime has it', async () => {
    await using box = await Runtime.create({
      files: { '/work/log': 'here\n' },
      tools: [fs(), sh(), python()],
    })
    using cell = box.sh.spawn('cat log | grep x | wc -l', { hostCommands: ['grep'] })
    const wait = await cell.next()
    expect(wait?.pending).toMatchObject([
      { name: 'sh.command', input: { argv: ['grep', 'x'], stdin: 'here\n' } },
    ])
    cell.resolve({ id: wait!.pending[0]!.id, value: { status: 0, stdout: 'p\nq\n' } })
    expect(await cell.next()).toBeUndefined()
    expect(cell.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: '2\n' })
    expect(() => box.sh.spawn('true', { hostCommands: Array(65).fill('grep') })).toThrow(
      expect.objectContaining({ code: 'unsupported' }),
    )
    // @ts-expect-error Python runs no commands.
    expect(() => box.py.spawn('1', { hostCommands: ['grep'] })).toThrow(
      expect.objectContaining({ code: 'unsupported' }),
    )
  })
})

describe('inspect', () => {
  test('reports each command and its verdicts without running any', async () => {
    await using box = await Runtime.create({ tools: [fs(), sh()] })
    // `./ls` names a utility only in /bin, and the write grant ends at /work.
    const report = await box.sh.inspect(
      'cd /bin && ./ls -a\ngrep --bogus x /work/a.txt > /etc/out\ndeploy',
    )
    const plain = { options: null, paths: [], reason: null, urls: [] }
    expect(report).toStrictEqual({
      commands: [
        { ...plain, argv: ['cd', '/bin'], kind: 'builtin', line: 1, name: 'cd' },
        { ...plain, argv: ['./ls', '-a'], kind: 'utility', line: 1, name: './ls', options: true },
        {
          ...plain,
          argv: ['grep', '--bogus', 'x', '/work/a.txt'],
          kind: 'utility',
          line: 2,
          name: 'grep',
          options: false,
          paths: [{ access: 'write', allowed: false, path: '/etc/out' }],
        },
        { ...plain, argv: ['deploy'], kind: 'unknown', line: 3, name: 'deploy' },
      ],
      complete: true,
      runnable: false,
      syntax: null,
    })
    // Inspection runs nothing, so the redirection creates no file.
    await box.sh.inspect('echo x > /work/out')
    await expect(box.fs.readFile('/work/out', 'utf8')).rejects.toThrow()
    // A view without `sh` refuses it.
    const refused = await box
      .scope({ tools: ['fs'] })
      .sh.inspect('true')
      .then(
        () => 'ran',
        (error: Runtime.HostError) => error.code,
      )
    expect(refused).toBe('denied')
  })
})

describe('inspect hostCommands', () => {
  test('reports a listed command as spawn sends it to the host', async () => {
    await using box = await Runtime.create({ tools: [fs(), sh(), python()] })
    const source = "echo a | grep a | wc -l; python3 -c 'print(1)'"
    const kinds = async (options?: Shell.Inspect) =>
      (await box.sh.inspect(source, options)).commands.map((command) => command.kind)
    expect(await kinds()).toStrictEqual(['builtin', 'utility', 'utility', 'utility'])
    expect(await kinds({ hostCommands: ['grep', 'python3'] })).toStrictEqual([
      'builtin',
      'unknown',
      'utility',
      'unknown',
    ])
    await expect(kinds({ exec: true, hostCommands: ['grep'] })).rejects.toMatchObject({
      code: 'unsupported',
    })
  })
})

describe('inspect python', () => {
  test('reports python -c as spawn and exec run it', async () => {
    await using box = await Runtime.create({ tools: [fs(), sh(), python()] })
    const source = "python3 -V || python3 -c 'print(6 * 7)'"
    // Spawn sends `python3 -V`, an option the runtime does not take, to the host and runs
    // `python3 -c` in the runtime.
    const kinds = (report: Shell.Inspection) => report.commands.map((command) => command.kind)
    expect(kinds(await box.sh.inspect(source))).toStrictEqual(['unknown', 'utility'])
    const cell = box.sh.spawn(source)
    const wait = await cell.next()
    expect(wait?.pending).toMatchObject([
      { name: 'sh.command', input: { argv: ['python3', '-V'] } },
    ])
    cell.resolve({ id: wait!.pending[0]!.id, value: { status: 1 } })
    expect(await cell.next()).toBeUndefined()
    expect(cell.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: '42\n' })
    cell.close()
    // Exec runs `python3 -c` too, and its host answers no command, so `python3 -V` is missing.
    expect(kinds(await box.sh.inspect(source, { exec: true }))).toStrictEqual([
      'unknown',
      'utility',
    ])
    expect(await box.sh.exec(source)).toStrictEqual({
      exitCode: 0,
      stderr: 'sh: line 1: python3: command not found\n',
      stdout: '42\n',
    })
  })
})

describe('exec', () => {
  test('runs pipelines and redirections on the private files', async () => {
    await using box = await Runtime.create({
      files: { '/work/names': 'Zoe\nAda\n' },
      tools: [javascript(), fs(), sh()],
    })
    expect(box.capabilities.languages).toStrictEqual(['js', 'sh'])
    // The file holds the sorted names after exit zero, and the pipe drains before EOF.
    expect(await box.sh.exec('sort names > sorted')).toStrictEqual({
      exitCode: 0,
      stderr: '',
      stdout: '',
    })
    expect(await box.fs.readFile('sorted', 'utf8')).toBe('Ada\nZoe\n')
    expect((await box.sh.exec("printf 'b\\na\\nb\\n' | sort -u | wc -l")).stdout).toBe('2\n')
    // GNU expr exits 2 on division by zero. The list continues after a failed command.
    expect(await box.sh.exec('printf x; expr 1 / 0; exit 7; printf y')).toStrictEqual({
      exitCode: 7,
      stderr: 'expr: division by zero\n',
      stdout: 'x',
    })
    expect((await box.sh.exec('printf a | grep b || echo none')).stdout).toBe('none\n')
    // A JavaScript write is visible to the next script, and an append sends only its suffix.
    await box.js.exec("await tools.fs.writeFile('log', 'A')")
    expect((await box.sh.exec('printf B >> log; cat log')).stdout).toBe('AB')
    // A guest's script runs as `sh.exec` does: an unknown command ends with bash's 127.
    const guest = await box.js.exec(
      "const r = await tools.sh.exec('cat log; nosuch'); text(JSON.stringify(r))",
    )
    expect(guest.output).toStrictEqual([
      {
        type: 'text',
        text: JSON.stringify({
          exitCode: 127,
          stderr: 'sh: line 1: nosuch: command not found\n',
          stdout: 'AB',
        }),
      },
    ])
  })

  test('reports failed commands as bash does', async () => {
    await using box = await Runtime.create({
      files: { '/work/log': '', '/work/secret/key': 'k' },
      tools: [fs(), sh()],
    })
    const code = (promise: Promise<unknown>) =>
      promise.then(
        () => 'ran',
        (error: Runtime.HostError) => error.code,
      )
    // No host PATH: an unknown command exits 127 after the append ran, as `bash -c` does.
    expect(await box.sh.exec('printf A >> log; cargo build')).toStrictEqual({
      exitCode: 127,
      stderr: 'sh: line 1: cargo: command not found\n',
      stdout: '',
    })
    expect(await box.sh.exec("printf 'A")).toStrictEqual({
      exitCode: 2,
      stderr: "sh: -c: line 1: unexpected EOF while looking for matching `''\n",
      stdout: '',
    })
    // A narrower view loses the secret, so the read fails and the list goes on.
    const narrow = box.scope({ permissions: { read: ['/work/log'], write: ['/work'] } })
    expect(await narrow.sh.exec('cat secret/key; printf B >> log')).toStrictEqual({
      exitCode: 0,
      stderr: 'cat: secret/key: Permission denied\n',
      stdout: '',
    })
    expect(await box.fs.readFile('log', 'utf8')).toBe('AB')
    expect((await narrow.sh.exec('cat log')).stdout).toBe('AB')
    // Without fs a script keeps its utilities but names no file. Without sh it cannot run.
    const streams = box.scope({ tools: ['sh'] })
    expect((await streams.sh.exec('echo hi | tr a-z A-Z')).stdout).toBe('HI\n')
    expect(await streams.sh.exec('cat log')).toStrictEqual({
      exitCode: 1,
      stderr: 'cat: log: Permission denied\n',
      stdout: '',
    })
    const files = box.scope({ tools: ['fs'] })
    expect(files.capabilities.languages).toStrictEqual([])
    expect(await code(files.sh.exec('echo hi'))).toBe('denied')
    // A revoked view and a closed owner run nothing.
    narrow.revoke()
    expect(await code(narrow.sh.exec('echo hi'))).toBe('closed')
  })

  test('lets timers run between slices and stops at close', async () => {
    // The default fuel lasts seconds, so a run that held the host fires no timer first.
    const box = await Runtime.create({ tools: [sh()] })
    let ticks = 0
    const ticker = setInterval(() => {
      ticks += 1
      if (ticks === 3) void box.close()
    }, 1)
    const failure = await box.sh.exec('while :; do :; done').catch((error: unknown) => error)
    clearInterval(ticker)
    expect(failure).toMatchObject({ code: 'closed' })
    expect(ticks).toBeGreaterThanOrEqual(3)
  })
})

describe('create', () => {
  test('installs alone', async () => {
    await using box = await Lite.create({ tools: [sh()] })
    expect(box).not.toHaveProperty('fs')
    expect(box.capabilities.languages).toStrictEqual(['sh'])
    const declarations = await box.declarations()
    expect(declarations).toContain('  sh: {')
    expect(declarations).not.toContain('  js: {')
    expect((await box.sh.exec('seq 3 | wc -l')).stdout).toBe('3\n')
    expect((await box.sh.exec('cat x')).stderr).toBe('cat: x: Permission denied\n')
  })
})
