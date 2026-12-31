/**
 * Build and stage the runtime core's modules: each library, with and without Intl, and with and
 * without the shell and Python. `blood/tools/host.sh` keeps one module per version of the sources,
 * so a staged module never predates the core.
 * Stage the Intl locale files beside them, which the package exports as `zembed/intl/<tag>.zint`.
 * @module
 */
import * as Child from 'node:child_process'
import * as Fs from 'node:fs/promises'
import * as Path from 'node:path'

const root = new URL('../../../', import.meta.url)
// CI builds the modules in one job and stages them from ZEMBED_CORE_WASM.
const prebuilt = process.env.ZEMBED_CORE_WASM

const destination = new URL('../src/internal/', import.meta.url)
await Fs.mkdir(destination, { recursive: true })
for (const name of await Fs.readdir(destination))
  if (name.endsWith('.wasm')) await Fs.rm(new URL(name, destination))
for (const image of ['esnext', 'web', 'node', 'esnext-intl', 'web-intl', 'node-intl'])
  for (const interpreters of ['', '-sh', '-py']) {
    const name = `zembed-core${`-${image}`.replace('-esnext', '')}${interpreters}.wasm`
    await Fs.copyFile(build({ image, interpreters, name }), new URL(name, destination))
  }

const locales = new URL('src/intl/data/', root)
const intl = new URL('../src/intl/', import.meta.url)
await Fs.rm(intl, { force: true, recursive: true })
await Fs.mkdir(intl, { recursive: true })
for (const name of await Fs.readdir(locales))
  // The locale, collation and zone tables are core data, which each Wasm module embeds.
  if (name.endsWith('.zint') && !['locale.zint', 'collation.zint', 'zones.zint'].includes(name))
    await Fs.copyFile(new URL(name, locales), new URL(name, intl))

/** Returns the path of a core module, which a prebuilt directory must hold. */
function build(options: { image: string; interpreters: string; name: string }): string {
  const { image, interpreters, name } = options
  if (prebuilt) return Path.join(prebuilt, name)

  return Child.execFileSync('blood/tools/host.sh', ['core', `core${interpreters}`, image], {
    cwd: root,
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'inherit'],
  }).trim()
}
