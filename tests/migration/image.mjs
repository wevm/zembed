/**
 * Resume a custom closure on another target and reject a different host contract. It builds three
 * runtimes on the realm that settle.js and image.js set up: the C library, the
 * core module, and the C library with another contract. Run it from the root, after `pnpm build`.
 * `image.mjs build native` or `build core` builds only that part, and prints its paths.
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as os from 'node:os'
import * as path from 'node:path'
import * as url from 'node:url'
import * as programs from '../sdk/programs.ts'

const root = path.join(import.meta.dirname, '../..')
const [, script, dist, command] = process.argv
if (dist === 'build') build(command)
else if (command) await host(dist, command)
else await exchange()

/** Returns the realm of a contract, whose scripts lie in `dir`. */
function realm(dir, contract) {
  // A retained function with more than 255 source positions needs a wide line table.
  const wide = path.join(dir, 'wide.js')
  fs.writeFileSync(wide, `globalThis.wide = x => {\n${'x++;\n'.repeat(300)}return x; };`)
  const scripts = [path.join(root, 'tests/migration/settle.js'), path.join(root, 'tests/migration/image.js'), wide]
  return { contract, scripts }
}

function build(part) {
  using temp = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-image-'))
  if (part === 'core') return console.log(programs.core(realm(temp.path, 'ledger-1')))
  for (const contract of ['ledger-1', 'ledger-2']) console.log(programs.library(realm(temp.path, contract)))
}

async function exchange() {
  using temp = fs.mkdtempDisposableSync(path.join(os.tmpdir(), 'zembed-image-'))
  const ledger = realm(temp.path, 'ledger-1')
  const native = programs.zig('sdk-image', ledger)
  const changed = programs.zig('sdk-image', realm(temp.path, 'ledger-2'))

  // The package on that realm: a copy whose one module holds it.
  const stage = path.join(temp.path, 'dist')
  fs.cpSync(path.join(root, 'bindings/ts/dist'), stage, {
    filter: (file) => !file.endsWith('.wasm'),
    recursive: true,
  })
  fs.writeFileSync(path.join(temp.path, 'package.json'), '{"type":"module"}')
  fs.copyFileSync(programs.core(ledger), path.join(stage, 'internal/zembed-core.wasm'))
  const portable = [process.execPath, '--no-warnings', script, stage]

  for (const [from, to] of [[[native], portable], [portable, [native]]]) {
    const snapshot = run(from, 'save')
    const paused = run(to, 'answer', snapshot)
    // Five initially, seven before the call, thirty from the host and 10,000 increments.
    for (let branch = 0; branch < 2; branch++)
      assert.equal(run(from, 'finish', paused).toString(), '10042')
    const wrong = child.spawnSync(changed, ['answer'], { input: snapshot, timeout: 20_000 })
    assert.equal(wrong.status, 1)
    // Another image wrote these intact bytes, so the refusal names a stale snapshot.
    assert.match(wrong.stderr.toString(), /error: StaleSnapshot/)
  }

  // Five initially and seven from the script. The default runtime installs the filesystem.
  for (const program of [[native], portable]) assert.equal(run(program, 'exec').toString(), '12')
}

function run(program, name, input) {
  const [file, ...args] = program
  return child.execFileSync(file, [...args, name], { input, maxBuffer: 8 << 20, timeout: 20_000 })
}

/** Runs one command of bindings/zig/tests/image.zig on the package in `folder`. */
async function host(folder, name) {
  const load = (file) => import(url.pathToFileURL(path.join(folder, file)).href)
  const { Runtime } = await load('index.js')
  const { fs: files, javascript } = await load('tools/index.js')
  await using runtime = await Runtime.create({ tools: [javascript({}), files({})] })
  const out = (bytes) => fs.writeFileSync(1, bytes)
  if (name === 'exec') {
    const { output } = await runtime.js.exec('text(ledger.add(7))')
    return out(output[0].text)
  }
  if (name === 'save') {
    const source = "ledger.add(7); text(String(await (await import('ledger')).default.settle()))"
    using cell = runtime.js.spawn(source, { limits: { slice: 1001 } })
    while (cell.state.status === 'paused') cell.proceed()
    assert.deepEqual(cell.state.pending.map((call) => call.input), [12])
    return out(cell.snapshot())
  }
  using cell = runtime.js.restore({ snapshot: fs.readFileSync(0) })
  if (name === 'answer') {
    cell.resolve({ id: cell.state.pending[0].id, value: 30 })
    assert.equal(cell.state.status, 'paused')
    return out(cell.snapshot())
  }
  while (cell.state.status === 'paused') cell.proceed()
  assert.equal(cell.state.status, 'ok')
  out(cell.state.events[0].text)
}
