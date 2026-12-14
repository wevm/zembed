#!/usr/bin/env node
/** Run the Verify groups locally or one partition on an Actions runner. @module */
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'

const ts = 'bindings/ts'
const store = 'specs/core/005-store/dst'
const oracles = path.resolve('.zig-cache/oracles')
const { GITHUB_SHA, WASM_OPT, ZIG } = process.env
if (ZIG) process.env.PATH = `${path.dirname(ZIG)}:${process.env.PATH}`

const zigGroups = {
  'zig/checks': () => zig('check-tools examples tidy trace'),
  'zig/e2e': () => zig('test-native jsdiff'),
  'zig/wasm': () => zig('test-hosts wasm budget'),
  'zig/simulation': () => {
    zig('sim')
    const sha = GITHUB_SHA ?? child.execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' })
    zig(`sim -Dseed=${Number.parseInt(sha.slice(0, 8), 16)} -Dseeds=200`)
  },
}

const rustGroups = {
  'rust/e2e': () => {
    run('cargo fmt --check')
    run('cargo clippy --locked --all-targets -- -D warnings')
    run('cargo test --locked --all-targets')
    run('cargo test --locked --all-targets --features node')
    run('cargo run --locked --example cell')
  },
  'rust/wasm': () => {
    run('rustup target add wasm32-unknown-unknown')
    run('cargo build --locked --release --target wasm32-unknown-unknown --example cell')
    const bytes = fs.readFileSync('target/wasm32-unknown-unknown/release/examples/cell.wasm')
    const { exports } = new WebAssembly.Instance(new WebAssembly.Module(bytes))
    if (typeof exports.main !== 'function' || exports.main(0, 0) !== 0) throw Error('cell.wasm')
  },
}

// All five suites use the same six Wasm images and the built TypeScript package.
const hostGroups = {
  'typescript/e2e': () => {
    run('pnpm check', { cwd: ts })
    run('pnpm check:types', { cwd: ts })
    run('pnpm test:coverage', { cwd: ts })
    run('pnpm example', { cwd: ts })
  },
  'typescript/package': testPackage,
  'sdk/conformance': () => {
    run('cargo build --locked --example parity')
    run('node tests/sdk/parity.ts')
  },
  'sdk/crash': () => run('node tests/sdk/crash.ts'),
  'sdk/simulation': () => {
    run('node specs/core/002-volume/dst/worker.ts')
    run('node specs/core/004-handoff/dst/head.ts')
    run(`${ts}/node_modules/.bin/tsc --noEmit --allowImportingTsExtensions --target esnext ` +
      `--module esnext --moduleResolution bundler --strict --noUncheckedIndexedAccess ` +
      `--types node --typeRoots ./${ts}/node_modules/@types`, { args: fs.globSync(`${store}/*.ts`) })
    for (const name of ['run', 'cells', 'edit', 'order']) run(`node ${store}/${name}.ts`)
  },
}

const compilerGroups = {
  'typescript/conformance': compareCompilers,
  'javascript/conformance': () => {
    const dir = fetchOracle('test262')
    run('git checkout -q FETCH_HEAD', { cwd: dir })
    const shard = process.env.TEST262_SHARD
    zig('test262', [`-Dtest262=${dir}`, ...(shard ? [`-Dtest262-shard=${shard}`] : [])])
  },
}

function run(command: string, options: run.Options = {}) {
  const { args: extra = [], cwd = '.' } = options
  const [bin, ...args] = command.split(' ')
  const result = child.spawnSync(bin!, [...args, ...extra], {
    cwd, encoding: 'utf8', maxBuffer: 16 << 20,
  })
  if (result.error) throw result.error
  if (result.status !== 0) {
    throw Error(`${[command, ...extra].join(' ')} (${result.signal ?? result.status})\n` +
      result.stdout + result.stderr)
  }
}
declare namespace run {
  type Options = { args?: readonly string[]; cwd?: string }
}

function zig(steps: string, extra: readonly string[] = []) {
  run(`zig build ${steps} -j4 --summary failures`, {
    args: WASM_OPT ? [...extra, `-Dwasm-opt=${WASM_OPT}`] : extra,
  })
}

function fetchOracle(name: string) {
  const lock = fs.readFileSync('oracle.lock', 'utf8')
  const row = lock.split('\n').find(line => line.startsWith(`${name} `))
  if (!row) throw Error(`Missing ${name} in oracle.lock`)
  const [, url, revision] = row.split(/\s+/)
  const dir = path.join(oracles, name)
  fs.mkdirSync(dir, { recursive: true })
  run('git init -q', { cwd: dir })
  run(`git fetch -q --depth=1 ${url} ${revision}`, { cwd: dir })
  return dir
}

function compareCompilers() {
  fetchOracle('djs')
  fetchOracle('ibex')
  run('npm install --ignore-scripts typescript@6.0.3 --prefix', { args: [oracles] })
  process.env.NODE_PATH = path.join(oracles, 'node_modules')
  zig('typescript type-parity -Dtype-count=16384', [`-Dtype-oracles=${oracles}`])
  zig('type-latency')
}

function buildHosts() {
  zig('install wasm wasm-ts sdk-parity')
  for (const lib of ['web', 'node']) zig(`wasm wasm-ts test-lib -Dlib=${lib} -p zig-out/${lib}`)
  run('pnpm install --frozen-lockfile', { cwd: ts })
  run('node scripts/version.ts', { cwd: ts })
  run('pnpm build', { cwd: ts })
}

function testPackage() {
  using consumer = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-'))
  run('node_modules/.bin/zile publish:prepare', { cwd: ts })
  try {
    run('npm pack --silent --pack-destination', { args: [consumer.path], cwd: ts })
    const archive = fs.readdirSync(consumer.path).find(file => file.endsWith('.tgz'))
    if (!archive) throw Error('Missing npm archive')
    run('npm install --ignore-scripts --prefix', {
      args: [consumer.path, path.join(consumer.path, archive)], cwd: ts,
    })
    for (const name of ['basic.ts', 'os.ts']) {
      fs.copyFileSync(`${ts}/examples/${name}`, path.join(consumer.path, name))
      run(`node ${name}`, { cwd: consumer.path })
    }
  } finally {
    run('node_modules/.bin/zile publish:post', { cwd: ts })
  }
}

function report(name: string, test: () => void) {
  const start = performance.now()
  process.stdout.write(`${name.padEnd(26)} `)
  try {
    test()
    process.stdout.write(`ok  ${((performance.now() - start) / 1000).toFixed(1)}s\n`)
    return true
  } catch (error) {
    process.stdout.write('failed\n')
    process.stderr.write(`${error instanceof Error ? error.message : error}\n`)
    process.exitCode = 1
    return false
  }
}

const groups = [zigGroups, rustGroups, hostGroups, compilerGroups]
const names = groups.flatMap(group => Object.keys(group))
const filters = process.argv.slice(2)
const matches = (name: string, filter: string) => name === filter || name.split('/').includes(filter)
if (filters.includes('--help') || filters.some(f => !names.some(name => matches(name, f)))) {
  process.stdout.write('Usage: ./test.ts [language | concern | language/concern] ...\n\n')
  process.stdout.write(`${names.join('\n')}\n`)
  process.exit(filters.includes('--help') ? 0 : 1)
}

for (const group of groups) {
  const selected = Object.entries(group).filter(entry =>
    !filters.length || filters.some(filter => matches(entry[0], filter)))
  if (!selected.length) continue
  if (group === hostGroups && !report('sdk/build', buildHosts)) continue
  for (const [name, test] of selected) report(name, test)
}
