/**
 * Run shell scripts on the private files through the owner and narrower views.
 * @module
 */
import { Sandbox } from 'zembed'
import { Sandbox as Lite } from 'zembed/lite'
import { fs, javascript, sh } from 'zembed/tools'
import { memory } from 'zembed/stores'

describe('exec', () => {
  test('runs pipelines and redirections on the private files', async () => {
    await using box = await Sandbox.create({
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
    // Guests do not reach the shell through `sandbox`.
    const guest = await box.js.exec("await tools.sh.exec('echo hi')")
    expect(guest.status).toBe('denied')
  })

  test('refuses a whole script before its first command', async () => {
    await using box = await Sandbox.create({
      files: { '/work/log': '', '/work/secret/key': 'k' },
      tools: [fs(), sh()],
    })
    const code = (promise: Promise<unknown>) =>
      promise.then(
        () => 'ran',
        (error: Sandbox.HostError) => error.code,
      )
    // No host PATH: an unknown command refuses the script and the append never runs.
    expect(await code(box.sh.exec('printf A >> log; cargo build'))).toBe('unsupported')
    expect(await code(box.sh.exec('printf A >> log; /bin/ls'))).toBe('unsupported')
    expect(await code(box.sh.exec("printf 'A"))).toBe('syntax')
    // A narrower view loses the secret, so the literal read refuses the whole list.
    const narrow = box.scope({ permissions: { read: ['/work/log'], write: ['/work'] } })
    expect(await code(narrow.sh.exec('printf A >> log; cat secret/key'))).toBe('denied')
    expect(await box.fs.readFile('log', 'utf8')).toBe('')
    expect((await narrow.sh.exec('cat log')).exitCode).toBe(0)
    // Without fs a script keeps its utilities but names no file. Without sh it cannot run.
    const streams = box.scope({ tools: ['sh'] })
    expect((await streams.sh.exec('echo hi | tr a-z A-Z')).stdout).toBe('HI\n')
    expect(await code(streams.sh.exec('cat log'))).toBe('denied')
    const files = box.scope({ tools: ['fs'] })
    expect(files.capabilities.languages).toStrictEqual([])
    expect(await code(files.sh.exec('echo hi'))).toBe('denied')
    // A revoked view and a closed owner run nothing.
    narrow.revoke()
    expect(await code(narrow.sh.exec('echo hi'))).toBe('closed')
  })
})

describe('create', () => {
  test('installs alone and refuses a store', async () => {
    await using box = await Lite.create({ tools: [sh()] })
    expect(box).not.toHaveProperty('fs')
    expect(box.capabilities.languages).toStrictEqual(['sh'])
    expect((await box.sh.exec('seq 3 | wc -l')).stdout).toBe('3\n')
    await expect(box.sh.exec('cat x')).rejects.toMatchObject({ code: 'denied' })
    // A stored volume publishes through its owner, which a script would bypass.
    await expect(Sandbox.create({ store: memory(), tools: [sh()] })).rejects.toMatchObject({
      code: 'unsupported',
    })
  })
})
