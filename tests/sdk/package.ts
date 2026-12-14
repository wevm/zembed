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

for (const name of ['basic.ts', 'os.ts']) {
  const file = path.join(consumer.path, name)
  fs.copyFileSync(`bindings/ts/examples/${name}`, file)
  child.execFileSync(process.execPath, [file], { cwd: consumer.path })
}
