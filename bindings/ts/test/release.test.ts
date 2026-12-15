/**
 * Run the release planner across pushes with separate version commits on tags.
 * @module
 */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs'
import * as Os from 'node:os'
import * as Path from 'node:path'

test('plans one patch or minor release and never republishes a tagged commit', () => {
  const cwd = Fs.mkdtempSync(Path.join(Os.tmpdir(), 'zembed-release-'))
  const file = (path: string) => Path.join(cwd, path)
  const git = (...args: string[]) => Child.execFileSync('git', args, { cwd })
  const commit = (message: string) => git('commit', '--allow-empty', '-qm', message)
  const plan = (...args: string[]) =>
    Child.execFileSync(process.execPath, ['bindings/ts/scripts/release.ts', ...args], {
      cwd,
      encoding: 'utf8',
      env: { ...process.env, GITHUB_OUTPUT: file('output') },
    })

  try {
    Fs.mkdirSync(file('bindings/ts'), { recursive: true })
    Fs.cpSync('scripts', file('bindings/ts/scripts'), { recursive: true })
    Fs.symlinkSync(Path.resolve('node_modules'), file('bindings/ts/node_modules'), 'junction')
    Fs.mkdirSync(file('bindings/rust'))
    for (const path of [
      'README.md',
      'Cargo.lock',
      'bindings/rust/Cargo.toml',
      'build.zig.zon',
      'bindings/ts/package.json',
    ])
      Fs.copyFileSync(Path.resolve('../..', path), file(path))
    Child.execFileSync(process.execPath, ['bindings/ts/scripts/version.ts', '0.4.9'], { cwd })
    Fs.writeFileSync(file('CHANGELOG.md'), '# Changelog\n')
    git('init', '-q')
    git('config', 'user.name', 'Release test')
    git('config', 'user.email', 'release@example.org')
    git(
      'add',
      'bindings/ts/package.json',
      'CHANGELOG.md',
      'README.md',
      'Cargo.lock',
      'bindings/rust/Cargo.toml',
      'build.zig.zon',
    )
    commit('feat!: remove an old API')
    git('tag', 'v0.4.9')
    expect(plan()).toBe('')

    commit(
      'feat: add timers!\n\nRelease example:\n```js\nsetTimeout(run, 10)\n```\n\nChecks passed.',
    )
    commit('fix(cell): keep pending calls')
    const notes = [
      '### Features',
      '- Added timers.',
      '  ```js\n  setTimeout(run, 10)\n  ```',
      '### Fixes',
      '- Kept pending calls.',
    ].join('\n\n')
    expect(plan()).toBe(`## 0.4.10\n\n${notes}\n`)

    commit('feat(cell)!: drop a flag\n\nRelease example:\n```diff\n-run(true)\n+run()\n```')
    commit(
      'refactor!: rename a method\n\n```sh\nprivate-check\n```\n\nRelease example:\n\n' +
        '```ts\n// Before\ncell.run()\n// After\ncell.exec()\n```',
    )
    const entry = [
      '## 0.5.0',
      notes,
      '### Breaking changes',
      '- Renamed a method.',
      '  ```ts\n  // Before\n  cell.run()\n  // After\n  cell.exec()\n  ```',
      '- Dropped a flag.',
      '  ```diff\n  -run(true)\n  +run()\n  ```',
    ].join('\n\n')
    expect(plan('--write')).toBe(`${entry}\n`)
    expect(Fs.readFileSync(file('CHANGELOG.md'), 'utf8')).toBe(`# Changelog\n\n${entry}\n`)
    expect(Fs.readFileSync(file('output'), 'utf8')).toBe('publish=v0.5.0\n')
    Child.execFileSync(process.execPath, ['bindings/ts/scripts/version.ts'], { cwd })
    git('switch', '-q', '--detach')
    git('add', '-u')
    commit('chore: release v0.5.0')
    git('tag', 'v0.5.0')
    git('switch', '-q', '-')
    expect(plan('--write')).toBe('')
    commit('docs: update examples')
    expect(plan('--write')).toBe('## 0.5.1\n\n- Updated examples.\n')
    expect(Fs.readFileSync(file('CHANGELOG.md'), 'utf8')).toContain('## 0.5.0\n')
  } finally {
    Fs.rmSync(cwd, { recursive: true, force: true })
  }
})
