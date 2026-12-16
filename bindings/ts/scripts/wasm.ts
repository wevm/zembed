/**
 * Build and stage the two syntax variants of each library, and its typed Intl variant.
 * `zig build ts-wasm` runs first, so a staged image never predates the engine sources.
 * @module
 */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs/promises'

const root = new URL('../../../', import.meta.url)
const optimizer = process.env.WASM_OPT
Child.execFileSync(
  process.env.ZIG ?? 'zig',
  ['build', 'ts-wasm', ...(optimizer ? [`-Dwasm-opt=${optimizer}`] : [])],
  { cwd: root, stdio: 'inherit' },
)

const destination = new URL('../src/internal/', import.meta.url)
await Fs.mkdir(destination, { recursive: true })
for (const name of [
  'zembed-declarations.wasm',
  'zembed-fs.wasm',
  'zembed-sh.wasm',
  'zembed-store.wasm',
])
  await Fs.copyFile(new URL(`zig-out/bin/${name}`, root), new URL(name, destination))
for (const lib of ['', 'web', 'node']) {
  for (const syntax of ['', '-ts']) {
    const source = `zig-out/${lib}/bin/zembed-cell${syntax}.wasm`
    const name = `zembed-cell${lib ? `-${lib}` : ''}${syntax}.wasm`
    await Fs.copyFile(new URL(source, root), new URL(name, destination))
  }
  // Each Intl and Temporal image ships only with both parsers.
  const source = `zig-out/${lib || 'esnext'}-intl/bin/zembed-cell-ts.wasm`
  const name = `zembed-cell${lib ? `-${lib}` : ''}-intl-ts.wasm`
  await Fs.copyFile(new URL(source, root), new URL(name, destination))
}
