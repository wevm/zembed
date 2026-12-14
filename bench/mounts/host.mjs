// Use the same one-call batch boundary for both wasm builds.
import * as fs from 'node:fs'

const [, , path, sessions, total] = process.argv
const count = Number(sessions)
const rounds = Number(total) / count
const module = new WebAssembly.Module(fs.readFileSync(path))
const { prepare, run } = new WebAssembly.Instance(module).exports
prepare(count)
if (rounds && !run(count, rounds)) throw Error('Warmup failed')
const start = process.hrtime.bigint()
const cpu = process.cpuUsage()
const sum = run(count, rounds || 1)
const { user, system } = process.cpuUsage(cpu)
const wall = process.hrtime.bigint() - start
process.stdout.write(`${sum},${wall},${(user + system) * 1000}\n`)
