/**
 * Check all three SDK manifests or apply a shared release version.
 * @module
 */
import * as Fs from 'node:fs/promises'
import manifest from '../package.json' with { type: 'json' }

const root = new URL('../../../', import.meta.url)
const version = process.argv[2] ?? manifest.version
const write = version !== manifest.version
const files = [
  ['bindings/ts/package.json', /^(  "version": ")[^"]+"/m],
  ['build.zig.zon', /^(    \.version = ")[^"]+"/m],
  ['bindings/rust/Cargo.toml', /^(version = ")[^"]+"/m],
  ['Cargo.lock', /^(name = "zembed"\nversion = ")[^"]+"/m],
] as const

for (const [path, pattern] of files) {
  const file = new URL(path, root)
  const text = await Fs.readFile(file, 'utf8')
  if (!pattern.test(text)) throw new Error(`Missing zembed version in ${path}`)

  const updated = text.replace(pattern, `$1${version}"`)
  if (updated === text) continue
  if (!write) throw new Error(`Expected zembed ${manifest.version} in ${path}`)
  await Fs.writeFile(file, updated)
}

// Before the first tag the two native installers pin the latest commit instead.
if (write) {
  const readme = new URL('README.md', root)
  const text = await Fs.readFile(readme, 'utf8')
  const tag = `v${version}`
  const updated = text
    .replace('# TypeScript (npm, from the first release).', '# TypeScript.')
    .replace(/^npm install zembed.*$/m, `npm install zembed@${version}`)
    .replace(
      /^zig fetch --save git\+https:.*$/m,
      `zig fetch --save git+https://github.com/wevm/zembed.git#${tag}`,
    )
    .replace(
      /^cargo add --git .*$/m,
      `cargo add --git https://github.com/wevm/zembed --tag ${tag} zembed`,
    )
  await Fs.writeFile(readme, updated)
}
