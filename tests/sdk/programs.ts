/**
 * Locate the programs a suite drives, built from this checkout's sources. No caller names a path
 * under an output folder, so a program of older sources is never found.
 * @module
 */
import * as child from 'node:child_process'
import * as path from 'node:path'

const root = path.join(import.meta.dirname, '../..')

/** Returns a cell program: for this machine, or one of its Wasm modules. */
export function cell(options: cell.Options = {}): string {
  const { image = 'esnext', target = 'host' } = options

  return build({}, 'cell', target, image)
}

export declare namespace cell {
  type Options = { image?: string; target?: 'host' | 'wasm' | 'wasm-ts' }
}

/** Returns the core module for JavaScript hosts, without the shell and Python. */
export function core(options: Realm = {}): string {
  return build(options, 'core', 'core', options.image ?? 'esnext')
}

/** Returns the C library for this machine. A release's has no SQLite. */
export function library(options: library.Options = {}): string {
  const { image = 'esnext', sqlite = true } = options

  return build({ ...options, sqlite }, 'lib', 'host', image)
}

export declare namespace library {
  type Options = Realm & { sqlite?: boolean }
}

/** The realm a build starts from: an image, and a host's own setup scripts and contract. */
export type Realm = { contract?: string; image?: string; scripts?: readonly string[] }

/**
 * Returns a program of `bindings/zig/build.zig`, linked with the library of a realm.
 * ZEMBED_ZIG_HOSTS names a folder of prebuilt programs of the default realm instead.
 */
export function zig(name: string, options: Realm = {}): string {
  const { image = 'esnext', scripts } = options
  const prebuilt = process.env.ZEMBED_ZIG_HOSTS
  if (prebuilt && image === 'esnext' && !scripts) return path.resolve(root, prebuilt, name)

  const linked = library(options)
  const [lib, intl] = image.split('-')
  const prefix = path.join(path.dirname(linked), 'zig')
  const args = ['build', name, `-Dlibrary=${linked}`, `-Dlib=${lib}`, '--prefix', prefix]
  if (intl) args.push('-Dintl')
  child.execFileSync('zig', [...args, '-Dsqlite'], {
    cwd: path.join(root, 'bindings/zig'),
    stdio: ['ignore', 'inherit', 'inherit'],
  })
  return path.join(prefix, 'bin', name)
}

function build(options: library.Options, ...args: readonly string[]): string {
  const { contract = '', scripts = [], sqlite = false } = options
  return child.execFileSync('blood/tools/host.sh', args, {
    cwd: root,
    encoding: 'utf8',
    env: {
      ...process.env,
      ZEMBED_CONTRACT: contract,
      ZEMBED_SCRIPTS: scripts.join(' '),
      ZEMBED_SQLITE: sqlite ? '1' : '0',
    },
    stdio: ['ignore', 'pipe', 'inherit'],
  }).trim()
}
