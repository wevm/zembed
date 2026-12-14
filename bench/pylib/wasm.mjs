/** Run the same metered batch as the native comparison host. @module */
import * as fs from 'node:fs'

const [, , path, workload, repetitions, mode] = process.argv
const count = Number(repetitions)
const warm = mode === 'warm'
if (!path || !workload || !Number.isSafeInteger(count) || count < 1 || count > 0xffffffff)
  throw new Error('Expected module, workload and count.')
if (process.argv.length !== (warm ? 6 : 5)) throw new Error('Expected optional warm mode.')
const module = new WebAssembly.Module(fs.readFileSync(path))
if (WebAssembly.Module.imports(module).length) throw new Error('Unexpected host import.')
const { sample } = new WebAssembly.Instance(module).exports
const index = ['dot', 'group', 'plot', 'json', 'vectors', 'rows', 'line', 'records'].indexOf(workload)
if (typeof sample !== 'function' || sample(index, warm ? 50 : count) !== 0)
  throw new Error(`Failed ${workload} batch.`)

if (warm) {
  const start = process.hrtime.bigint()
  const cpu = process.cpuUsage()
  for (let remaining = count; remaining > 0; remaining -= 50) {
    if (sample(index, Math.min(remaining, 50)) !== 0) throw new Error(`Failed ${workload} batch.`)
  }
  const { user, system } = process.cpuUsage(cpu)
  const elapsed = process.hrtime.bigint() - start
  process.stdout.write(`${elapsed} ${(user + system) * 1000}\n`)
}
