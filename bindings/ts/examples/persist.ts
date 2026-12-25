/** Keep shell and Python edits in a store, and read them from a new owner's JavaScript. @module */
import * as assert from 'node:assert/strict'
import { Runtime } from 'zembed'
import { memory } from 'zembed/stores'
import { fs, javascript, python, sh } from 'zembed/tools'

// Shell and Python write a build number on the stored files.
const store = memory()
const tools = [javascript(), sh(), python(), fs()]
await using runtime = await Runtime.create({ store, tools })
await runtime.sh.exec('printf 120 > build')
await runtime.py.exec(`n = int(open('build').read())
open('build', 'w').write(str(n + 8))`)

// Each script committed its edits, so a new owner needs no checkpoint.
await using next = await Runtime.restore({ store, tools })
const run = await next.js.exec("text(await tools.fs.readFile('build', 'utf8'))")
console.log(run.output) // [{ type: 'text', text: '128' }]
assert.deepEqual(run.output, [{ text: '128', type: 'text' }])
