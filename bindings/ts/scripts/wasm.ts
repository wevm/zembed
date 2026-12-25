/**
 * Build and stage the runtime core's modules: each library, with and without Intl, and with and
 * without the shell. `zig build ts-wasm` runs first, so a staged module never predates the core.
 * Stage the Intl locale files beside them, which the package exports as `zembed/intl/<tag>.zint`.
 * @module
 */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs/promises'

const root = new URL('../../../', import.meta.url)
const optimizer = process.env.WASM_OPT
// CI builds the modules in one job and stages them from ZEMBED_CORE_WASM.
const prebuilt = process.env.ZEMBED_CORE_WASM
Child.execFileSync(
  process.env.ZIG ?? 'zig',
  [
    'build',
    'ts-wasm',
    ...(optimizer ? [`-Dwasm-opt=${optimizer}`] : []),
    ...(prebuilt ? [`-Dcore-wasm=${prebuilt}`] : []),
  ],
  { cwd: root, stdio: 'inherit' },
)

const source = new URL('zig-out/core-wasm/', root)
const destination = new URL('../src/internal/', import.meta.url)
await Fs.mkdir(destination, { recursive: true })
for (const name of await Fs.readdir(destination))
  if (name.endsWith('.wasm')) await Fs.rm(new URL(name, destination))
for (const name of await Fs.readdir(source))
  if (name.endsWith('.wasm')) await Fs.copyFile(new URL(name, source), new URL(name, destination))

const locales = new URL('src/intl/data/', root)
const intl = new URL('../src/intl/', import.meta.url)
await Fs.rm(intl, { force: true, recursive: true })
await Fs.mkdir(intl, { recursive: true })
for (const name of await Fs.readdir(locales))
  // The locale, collation and zone tables are core data, which each Wasm module embeds.
  if (name.endsWith('.zint') && !['locale.zint', 'collation.zint', 'zones.zint'].includes(name))
    await Fs.copyFile(new URL(name, locales), new URL(name, intl))
