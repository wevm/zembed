/**
 * @module Run one benchmark script on a sandboxed shell for JavaScript hosts: Zembed's
 * TypeScript SDK, just-bash, or psh's Wasm module. `bench/shells/runner.zig` spawns it.
 *
 * node host.mjs SHELL DIR SCRIPT REPORT [RUNS]
 *
 * Each run creates a sandbox that holds every file below DIR under `/work`, then runs SCRIPT
 * there. DIR `-` seeds no files. The first run's stdout and stderr go to this process's, and
 * its status becomes the exit code. REPORT receives the nanoseconds of creation and of the
 * script, one line per run.
 */
import * as fs from 'node:fs'
import * as path from 'node:path'

const [, , shell, dir, scriptPath, reportPath, runsText = '1'] = process.argv
const script = fs.readFileSync(scriptPath, 'utf8')
const files = dir === '-' ? [] : walk(dir)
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

/** A function that creates one sandbox and returns its `exec` and `close`. */
async function opener(name) {
  if (name === 'zembed') {
    // The SDK compiled to JavaScript, as the package ships: Node would strip types per import.
    const root = process.env.ZEMBED_BENCH_TS
    if (!root) throw new Error('ZEMBED_BENCH_TS names the compiled TypeScript SDK')
    const { Sandbox } = await import(path.join(root, 'src/index.js'))
    const { sh } = await import(path.join(root, 'src/tools/index.js'))
    return async () => {
      const sandbox = await Sandbox.create({
        files: Object.fromEntries(files),
        // The SDK's ceilings: 10 billion fuel, and the default 64 MiB heap.
        limits: { fuel: 10_000_000_000 },
        tools: [sh()],
      })
      return {
        close: () => sandbox.close(),
        exec: async (source) => {
          const result = await sandbox.sh.exec(source)
          return { status: result.exitCode, stderr: result.stderr, stdout: result.stdout }
        },
      }
    }
  }
  if (name === 'just-bash') {
    const { Bash } = await import('just-bash')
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
      const seeded = Object.fromEntries(files)
      const bash = new Bash({ cwd: '/work', env, executionLimits, files: seeded })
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
    return async () => {
      compiled ??= await WebAssembly.compile(bytes)
      const psh = await loadPsh(compiled)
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
  const sandbox = await open()
  const created = process.hrtime.bigint()
  const result = await sandbox.exec(script)
  const done = process.hrtime.bigint()
  await sandbox.close()
  lines.push(`${created - start} ${done - created}`)
  first ??= result
}
fs.writeFileSync(reportPath, `${lines.join('\n')}\n`)
// bench/shells/trace.py holds the process after the work, the same way for every shell.
const idle = Number(process.env.ZEMBED_BENCH_IDLE_MS ?? 0)
if (idle > 0) await new Promise((resolve) => setTimeout(resolve, idle))
process.stderr.write(first.stderr)
process.stdout.write(first.stdout, () => process.exit(first.status))
