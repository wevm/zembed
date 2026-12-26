/** @module Run the public examples from an installed tarball. */
import * as child from 'node:child_process'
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

// The declarations example reads Standard JSON Schema from the package's Zod.
const zod = fs.realpathSync('bindings/ts/node_modules/zod')
fs.symlinkSync(zod, path.join(consumer.path, 'node_modules/zod'))

function run(source: string) {
  const file = path.join(consumer.path, path.basename(source))
  fs.copyFileSync(source, file)
  child.execFileSync(process.execPath, [file], { cwd: consumer.path })
}

run('bindings/ts/examples/basic.ts')
run('bindings/ts/examples/checkpoint.ts')
run('bindings/ts/examples/declarations.ts')
run('bindings/ts/examples/deterministic.ts')
run('bindings/ts/examples/loop.ts')
run('bindings/ts/examples/replay.ts')
run('bindings/ts/examples/inputs.ts')
run('bindings/ts/examples/network.ts')
run('bindings/ts/examples/pandas.ts')
run('bindings/ts/examples/search.ts')
run('bindings/ts/examples/shell.ts')
run('bindings/ts/examples/shipping.ts')
run('bindings/ts/examples/images.ts')
run('bindings/ts/examples/locales.ts')
run('bindings/ts/examples/os.ts')
run('bindings/ts/examples/prefetch.ts')
run('bindings/ts/examples/store.ts')
run('bindings/ts/examples/tools.ts')
run('bindings/ts/examples/hands.ts')

// A runtime loads only the module its options select, so a files-only machine needs only the
// default module.
const internal = path.join(consumer.path, 'node_modules/zembed/dist/internal')
for (const name of fs.globSync('zembed-core-*.wasm', { cwd: internal }))
  fs.unlinkSync(path.join(internal, name))
run('bindings/ts/examples/files.ts')
run('tests/sdk/os.ts')
