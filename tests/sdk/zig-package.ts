/**
 * Build and run a Zig consumer from a packed release of this checkout.
 *
 * `zig-package.ts [TAG ARCHIVES]`: a release passes its tag and the folder of its archives. Without them,
 * one library of this checkout stands in for the release.
 * @module
 */
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import * as url from 'node:url'
import * as programs from './programs.ts'

// No file or cache of this checkout is reachable from the consumer.
using temp = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-zig-package-'))
const release = path.join(temp.path, 'release')
const stage = path.join(temp.path, 'stage')
const consumer = path.join(temp.path, 'consumer')
const env = { ...process.env, ZIG_GLOBAL_CACHE_DIR: path.join(temp.path, 'cache') }
const run = (file: string, args: readonly string[], cwd = '.') =>
  child.execFileSync(file, args, { cwd, encoding: 'utf8', env, stdio: ['ignore', 'pipe', 'inherit'] }).trim()

// The release's library, under the name that build.zig derives from the target and image.
const [, , tag = 'v0.0.0', archives] = process.argv
const arch = process.arch === 'arm64' ? 'aarch64' : 'x86_64'
const triple = `${arch}-${process.platform === 'darwin' ? 'apple-darwin' : 'unknown-linux-gnu'}`
const asset = `zembedcore-${tag}-${triple}-esnext.tar.gz`
fs.mkdirSync(release)
// The consumer links this machine's library alone, and Zig takes 7 s for each one it pins.
if (archives) fs.copyFileSync(path.join(archives, asset), path.join(release, asset))
else {
  fs.copyFileSync(programs.library({ sqlite: false }), path.join(temp.path, 'libzembedcore.a'))
  run('tar', ['-czf', path.join(release, asset), '-C', temp.path, 'libzembedcore.a'])
}

// The release commit pins the libraries in build.zig.zon, and GitHub packs that commit.
fs.mkdirSync(stage)
const commit = run('git', ['stash', 'create']) || 'HEAD'
const source = path.join(temp.path, 'source.tar')
run('git', ['archive', '-o', source, commit])
run('tar', ['-xf', source, '-C', stage])
const zon = path.join(stage, 'build.zig.zon')
const base = url.pathToFileURL(release).href
run('zig', ['run', 'tools/zigpins.zig', '--', 'zig', zon, tag, release, base])
const archive = path.join(temp.path, 'zembed.tar.gz')
run('tar', ['-czf', archive, '-C', temp.path, 'stage'])

fs.cpSync('bindings/zig/tests/package', consumer, { recursive: true })
run('zig', ['fetch', '--save=zembed', archive], consumer)
run('zig', ['build', 'run'], consumer)
