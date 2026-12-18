/**
 * Run Python on the private files through the owner, narrower views and guests.
 * @module
 */
import { Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs, javascript, python, sh } from 'zembed/tools'
import { memory } from 'zembed/stores'

const code = (promise: Promise<unknown>) =>
  promise.then(
    () => 'ran',
    (error: Sandbox.HostError) => error.code,
  )

describe('exec', () => {
  test('runs on the files JavaScript and the shell see', async () => {
    await using box = await Sandbox.create({
      files: { '/work/names': 'Zoe\nAda\n' },
      tools: [javascript(), fs(), sh(), python()],
    })
    expect(box.capabilities.languages).toStrictEqual(['js', 'sh', 'py'])
    // A relative path starts at /work, and the shell reads what Python wrote.
    expect(
      await box.py.exec("open('sorted', 'w').write(''.join(sorted(open('names'))))"),
    ).toStrictEqual({ exitCode: 0, stderr: '', stdout: '' })
    expect((await box.sh.exec('cat /work/sorted')).stdout).toBe('Ada\nZoe\n')
    await box.js.exec("await tools.fs.appendFile('sorted', 'Bo\\n')")
    expect(
      (await box.py.exec("import os\nprint(os.listdir('.'), open('sorted').read().split())"))
        .stdout,
    ).toBe("['names', 'sorted'] ['Ada', 'Zoe', 'Bo']\n")
    // An uncaught exception prints its traceback and exits 1, as `python -c` does.
    expect(await box.py.exec("print('a')\n1/0")).toStrictEqual({
      exitCode: 1,
      stderr:
        'Traceback (most recent call last):\n  File "<string>", line 2, in <module>\nZeroDivisionError: division by zero\n',
      stdout: 'a\n',
    })
    expect((await box.py.exec('import sys\nsys.exit(3)')).exitCode).toBe(3)
    const piped = await box.py.exec('import sys\nprint(sys.argv, sys.stdin.read().upper())', {
      argv: ['x'],
      stdin: 'hi',
    })
    expect(piped.stdout).toBe("['-c', 'x'] HI\n")
  })

  test('checks file grants at each call', async () => {
    await using box = await Sandbox.create({
      files: { '/work/log': '', '/work/secret/key': 'k' },
      tools: [fs(), python()],
    })
    // A narrower view loses the secret, so the read raises and the next write lands.
    const narrow = box.scope({ permissions: { read: ['/work/log'], write: ['/work'] } })
    const probe = [
      'try:',
      "    open('secret/key')",
      'except PermissionError as e:',
      '    print(e)',
      "open('log', 'a').write('B')",
    ].join('\n')
    expect(await narrow.py.exec(probe)).toStrictEqual({
      exitCode: 0,
      stderr: '',
      stdout: "[Errno 13] Permission denied: 'secret/key'\n",
    })
    expect(await box.fs.readFile('log', 'utf8')).toBe('B')
    expect((await box.py.exec("print(open('secret/key').read())")).stdout).toBe('k\n')
    // Without fs a source computes but names no file. Without py it cannot run.
    const compute = box.scope({ tools: ['py'] })
    expect((await compute.py.exec('print(sum(range(10)))')).stdout).toBe('45\n')
    expect((await compute.py.exec("import os\nprint(os.path.exists('log'))")).stdout).toBe(
      'False\n',
    )
    const files = box.scope({ tools: ['fs'] })
    expect(files.capabilities.languages).toStrictEqual([])
    expect(await code(files.py.exec('print(1)'))).toBe('denied')
    // A view's fuel limit stops a loop that never ends.
    const short = box.scope({ limits: { fuel: 1_000_000 } })
    expect(await code(short.py.exec('while True: pass'))).toBe('limit')
    // A revoked view runs nothing.
    narrow.revoke()
    expect(await code(narrow.py.exec('print(1)'))).toBe('closed')
  })

  test('lets timers run between slices and stops at close', async () => {
    // The fuel lasts seconds, so a run that held the host fires no timer before its end.
    const box = await Sandbox.create({ limits: { fuel: 200_000_000 }, tools: [python()] })
    let ticks = 0
    const ticker = setInterval(() => {
      ticks += 1
      if (ticks === 3) void box.close()
    }, 1)
    const failure = await box.py.exec('while True: pass').catch((error: unknown) => error)
    clearInterval(ticker)
    expect(failure).toMatchObject({ code: 'closed' })
    expect(ticks).toBeGreaterThanOrEqual(3)
  })

  test('serves guests through tools.py.exec', async () => {
    await using box = await Sandbox.create({
      files: { '/work/prices.csv': 'apple,3\npear,5\n' },
      tools: [javascript(), fs(), python()],
    })
    const run = await box.js.exec(
      "const r = await tools.py.exec(\"print(sum(int(l.split(',')[1]) for l in open('prices.csv')))\")\ntext(JSON.stringify(r))",
    )
    expect(run.output).toStrictEqual([
      { text: '{"exitCode":0,"stderr":"","stdout":"8\\n"}', type: 'text' },
    ])
    // A view without py denies the call.
    const guest = await box.scope({ tools: ['js', 'fs'] }).js.exec("await tools.py.exec('1')")
    expect(guest.status).toBe('denied')
  })
})

describe('spawn', () => {
  test('yields a script whose import the machine lacks as py.command', async () => {
    await using box = await Sandbox.create({ tools: [fs(), python()] })
    const source = "open('log', 'w').write('ran')\nimport numpy as np\nprint(np.ones(2))"
    const cell = box.py.spawn(source)
    const wait = await cell.next()
    expect(wait?.pending).toMatchObject([
      {
        input: { argv: [], cwd: '/work', modules: ['numpy'], source, stdin: '' },
        name: 'py.command',
      },
    ])
    const checkpoint = await cell.checkpoint()
    cell.close()

    const resumed = box.py.restore({ checkpoint })
    resumed.resolve({ id: wait!.pending[0]!.id, value: { status: 0, stdout: '[1. 1.]\n' } })
    expect(await resumed.next()).toBeUndefined()
    expect(resumed.result?.value).toStrictEqual({ exitCode: 0, stderr: '', stdout: '[1. 1.]\n' })
    resumed.close()
    // No guest code ran before the call, and a declined call runs the script in the cell.
    expect(await code(box.fs.readFile('log', 'utf8'))).toBe('not-found')
    const declined = box.py.spawn(source)
    const call = (await declined.next())!.pending[0]!
    declined.reject({ id: call.id, message: 'no hand' })
    expect(await declined.next()).toBeUndefined()
    expect(declined.result?.value?.stderr).toBe(
      'Traceback (most recent call last):\n  File "<string>", line 2, in <module>\n' +
        "ModuleNotFoundError: No module named 'numpy'\n",
    )
    expect(await box.fs.readFile('log', 'utf8')).toBe('ran')
    declined.close()
  })
})

describe('create', () => {
  test('installs alone and refuses a store', async () => {
    await using box = await Lite.create({ tools: [python()] })
    expect(box).not.toHaveProperty('fs')
    expect(box.capabilities.languages).toStrictEqual(['py'])
    expect(await box.declarations()).toContain('  py: {')
    expect((await box.py.exec('print(6 * 7)')).stdout).toBe('42\n')
    // A stored volume publishes through its owner, which a source would bypass.
    await expect(Sandbox.create({ store: memory(), tools: [python()] })).rejects.toMatchObject({
      code: 'unsupported',
    })
  })
})
