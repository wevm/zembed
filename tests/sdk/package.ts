/** @module Run the public examples from an installed tarball. */
import * as child from 'node:child_process'
import { strictEqual } from 'node:assert'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'

// Zile rewrites package.json and dist. Other suites read both in parallel.
using stage = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-package-'))
using consumer = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-consumer-'))
for (const file of ['package.json', 'src', 'tsconfig.json']) {
  fs.cpSync(`bindings/ts/${file}`, path.join(stage.path, file), { recursive: true })
}
fs.symlinkSync(path.resolve('bindings/ts/node_modules'), path.join(stage.path, 'node_modules'))

const zile = 'node_modules/.bin/zile'
child.execFileSync(zile, ['publish:prepare'], { cwd: stage.path })
const archive = child.execFileSync('npm', ['pack', '--silent'], { cwd: stage.path, encoding: 'utf8' })
child.execFileSync(zile, ['publish:post'], { cwd: stage.path })
child.execFileSync('npm', ['install', '--ignore-scripts', path.join(stage.path, archive.trim())], {
  cwd: consumer.path,
})

function run(source: string) {
  const file = path.join(consumer.path, path.basename(source))
  fs.copyFileSync(source, file)
  child.execFileSync(process.execPath, [file], { cwd: consumer.path })
}

run('bindings/ts/examples/basic.ts')
run('bindings/ts/examples/network.ts')
run('bindings/ts/examples/os.ts')
run('bindings/ts/examples/store.ts')

const example = path.join(consumer.path, 'recovery.ts')
fs.copyFileSync('bindings/ts/examples/recovery.ts', example)
function exchange(name: string, stdout: string) {
  const head = child.execFileSync(process.execPath, [example, `create-${name}`], { timeout: 10000 })
  const result = child.execFileSync(process.execPath, [example, `resume-${name}`], {
    input: head,
    timeout: 10000,
  })
  strictEqual(result.toString(), stdout)
}
exchange('js', 'AB')
exchange('lost', 'uncertain')

// A files-only machine must work without any interpreter image.
const internal = path.join(consumer.path, 'node_modules/zembed/dist/internal')
fs.unlinkSync(path.join(internal, 'zembed-recovery-cell.wasm'))
for (const name of fs.globSync('zembed-cell*.wasm', { cwd: internal }))
  fs.unlinkSync(path.join(internal, name))
// Lite and programs must not load stored owners, even through a shared dependency.
const recovery = path.join(internal, '../Recovery.js')
fs.renameSync(recovery, `${recovery}.disabled`)
run('bindings/ts/examples/jobs.ts')
fs.renameSync(`${recovery}.disabled`, recovery)
run('bindings/ts/examples/python.ts')
run('bindings/ts/examples/pylib.ts')
fs.copyFileSync('bindings/ts/examples/worker.ts', path.join(consumer.path, 'worker.ts'))
function mounted(name: string) {
  fs.copyFileSync(`bindings/ts/examples/${name}`, path.join(consumer.path, name))
  return child.execFileSync(process.execPath, [
    '--import', path.resolve('bindings/ts/scripts/resolve.ts'), name,
  ], { cwd: consumer.path, encoding: 'utf8' })
}
strictEqual(mounted('shell-checkpoint.ts'), '0 hello\n')
fs.unlinkSync(path.join(internal, 'zembed-shell-checkpoint.wasm'))
run('bindings/ts/examples/shell.ts')
// The live example shares a mount claim between the shell and Python.
mounted('mount.ts')
for (const name of ['zembed-jobs.wasm', 'zembed-python.wasm', 'zembed-sh.wasm'])
  fs.unlinkSync(path.join(internal, name))
run('bindings/ts/examples/files.ts')
run('bindings/ts/examples/fork.ts')
run('bindings/ts/examples/patch.ts')
run('tests/sdk/os.ts')

// A durable job needs only its own image, in both processes.
exchange('python', '42\n')
exchange('sh', 'hi')
// A copy-only deployment omits both interpreters, even when a host can grant scripts.
fs.unlinkSync(path.join(internal, 'zembed-recovery-programs.wasm'))
run('tests/sdk/recovery-base.ts')
const input = child.execFileSync(process.execPath, [example, 'create'], { timeout: 10000 })
const output = child.execFileSync(process.execPath, [example, 'resume'], { input, timeout: 10000 })
strictEqual(output.toString(), 'AB')
