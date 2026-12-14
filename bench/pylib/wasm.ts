/** Run the same metered batch as the native comparison host. @module */
import * as fs from 'node:fs'

const [, , path, workload, count] = process.argv
if (!path || !workload || !count) throw new Error('Expected module, workload and count.')
const module = new WebAssembly.Module(fs.readFileSync(path))
if (WebAssembly.Module.imports(module).length) throw new Error('Unexpected host import.')
const { sample } = new WebAssembly.Instance(module).exports
const index = ['dot', 'group', 'plot', 'json'].indexOf(workload)
if (typeof sample !== 'function' || sample(index, Number(count)) !== 0)
  throw new Error(`Failed ${workload} batch.`)
