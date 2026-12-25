/**
 * @module Run one benchmark script on a sandboxed shell for JavaScript hosts: Zembed's
 * TypeScript SDK, just-bash, or psh's Wasm module. `bench/shells/runner.zig` spawns it.
 *
 * node host.mjs SHELL DIR SCRIPT REPORT [RUNS]
 *
 * Each run creates a runtime that shows every file below DIR under `/work`, then runs SCRIPT
 * there. Zembed and just-bash read DIR on demand through a read-only layer that keeps the
 * script's edits in memory. psh's in-memory host receives a copy of every file. DIR `-` seeds
 * no files. The first run's stdout and stderr go to this process's, and
 * its status becomes the exit code. REPORT receives the nanoseconds of creation and of the
 * script, one line per run.
 */
import * as fs from 'node:fs'
import * as path from 'node:path'

const [, , shell, dir, scriptPath, reportPath, runsText = '1'] = process.argv
const script = fs.readFileSync(scriptPath, 'utf8')
const empty = dir === '-'
const runs = Number(runsText)
const env = { LC_ALL: 'C', TZ: 'UTC' }
const open = await opener(shell)

/** Every file below `root`, as pairs of a path under `/work` and its bytes. */
function walk(root) {
  return fs
    .readdirSync(root, { recursive: true, withFileTypes: true })
    .filter((entry) => entry.isFile())
    .map((entry) => {
      const file = path.join(entry.parentPath, entry.name)
      return [`/work/${path.relative(root, file)}`, fs.readFileSync(file)]
    })
    .sort(([a], [b]) => Number(a > b) - Number(a < b))
}

/**
 * A read-only Zembed backend over `root`. Node's errors carry the codes the SDK maps, such as
 * `ENOENT`, and the runtime keeps every edit in its own tree.
 */
function disk(root) {
  const host = (file) => path.join(root, file)
  const kind = (stat) => (stat.isDirectory() ? 'directory' : 'file')
  return {
    list: (file) =>
      fs.readdirSync(host(file), { withFileTypes: true }).map((entry) => ({
        name: entry.name,
        type: kind(entry),
      })),
    read: (file) => fs.readFileSync(host(file)),
    stat: (file) => {
      const stat = fs.statSync(host(file))
      return { size: stat.isDirectory() ? 0 : stat.size, type: kind(stat) }
    },
  }
}

/** A function that creates one runtime and returns its `exec` and `close`. */
async function opener(name) {
  if (name === 'zembed') {
    // The SDK compiled to JavaScript, as the package ships: Node would strip types per import.
    const root = process.env.ZEMBED_BENCH_TS
    if (!root) throw new Error('ZEMBED_BENCH_TS names the compiled TypeScript SDK')
    const { Runtime } = await import(path.join(root, 'src/index.js'))
    const { fs: files, sh } = await import(path.join(root, 'src/tools/index.js'))
    const backend = empty ? undefined : disk(dir)
    return async () => {
      const runtime = await Runtime.create({
        // The SDK's ceilings: 10 billion fuel, and the default 64 MiB heap.
        limits: { fuel: 10_000_000_000 },
        tools: backend ? [sh(), files({ backend })] : [sh()],
      })
      return {
        close: () => runtime.close(),
        exec: async (source) => {
          const result = await runtime.sh.exec(source)
          return { status: result.exitCode, stderr: result.stderr, stdout: result.stdout }
        },
      }
    }
  }
  if (name === 'just-bash') {
    const { Bash, OverlayFs } = await import('just-bash')
    const big = 2 ** 31 - 1
    const executionLimits = {
      maxArrayElements: big,
      maxCallDepth: 10000,
      maxCommandCount: big,
      maxLoopIterations: big,
      maxAwkIterations: big,
      maxSedIterations: big,
      maxJqIterations: big,
      maxWorkUnits: big,
    }
    return async () => {
      const overlay = empty ? {} : { fs: new OverlayFs({ mountPoint: '/work', root: dir }) }
      // Bun's file reads under OverlayFs construct a FinalizationRegistry, which just-bash's
      // defense in depth blocks unless the host lists it, as its own error message advises.
      const defenseInDepth = process.versions.bun
        ? { excludeViolationTypes: ['finalization_registry'] }
        : undefined
      const bash = new Bash({ cwd: '/work', defenseInDepth, env, executionLimits, ...overlay })
      return {
        close: () => {},
        exec: async (source) => {
          const result = await bash.exec(source)
          return { status: result.exitCode, stderr: result.stderr, stdout: result.stdout }
        },
      }
    }
  }
  if (name === 'psh') {
    const root = process.env.ZEMBED_BENCH_PSH
    if (!root) throw new Error('ZEMBED_BENCH_PSH names the psh checkout')
    const { loadPsh } = await import(path.join(root, 'js/psh.mjs'))
    const bytes = fs.readFileSync(path.join(root, 'target/wasm/psh.wasm'))
    let compiled
    let files
    return async () => {
      compiled ??= await WebAssembly.compile(bytes)
      const psh = await loadPsh(compiled)
      files ??= empty ? [] : walk(dir)
      for (const [file, data] of files) psh.host.fs.writeFile(file, data)
      return {
        close: () => {},
        exec: async (source) => {
          const result = await psh.run(source, { cwd: '/work', env })
          return { status: result.status, stderr: result.stderrBytes, stdout: result.stdoutBytes }
        },
      }
    }
  }
  throw new Error(`unknown shell ${name}`)
}

const lines = []
let first
for (let run = 0; run < runs; run++) {
  const start = process.hrtime.bigint()
  const runtime = await open()
  const created = process.hrtime.bigint()
  const result = await runtime.exec(script)
  const done = process.hrtime.bigint()
  await runtime.close()
  lines.push(`${created - start} ${done - created}`)
  first ??= result
}
fs.writeFileSync(reportPath, `${lines.join('\n')}\n`)
// bench/shells/trace.py holds the process after the work, the same way for every shell.
const idle = Number(process.env.ZEMBED_BENCH_IDLE_MS ?? 0)
if (idle > 0) await new Promise((resolve) => setTimeout(resolve, idle))
process.stderr.write(first.stderr)
process.stdout.write(first.stdout, () => process.exit(first.status))
