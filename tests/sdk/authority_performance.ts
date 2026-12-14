/** Compare inherited and explicit grants on warm TypeScript and Wasm views. @module */
import * as assert from 'node:assert/strict'
import { Os } from '../../bindings/ts/dist/index.js'
import { javascript } from '../../bindings/ts/dist/programs/index.js'

const file = { path: '/work/log' }
const tool = { source: 'text(2 * await tools.price())' }
await using os = await Os.create({
  files: { [file.path]: 'A' },
  programs: [javascript({ lib: ['node'], tools: { price: () => 21 } })],
})
const grants = { permissions: { read: ['/work'] }, tools: ['price'] }
const parent = os.scope(grants)
const views = { inherited: parent.scope({}), explicit: parent.scope(grants) }
assert.deepEqual(views.inherited.capabilities, views.explicit.capabilities)

type Workload = {
  count: number
  expected: unknown
  run(view: Os.View<'fs' | 'js'>): Promise<unknown>
}

async function batch(view: Os.View<'fs' | 'js'>, workload: Workload) {
  const { count, expected, run } = workload
  const results = new Array<unknown>(count)
  const start = process.hrtime.bigint()
  for (let i = 0; i < count; i++) results[i] = await run(view)
  const elapsed = process.hrtime.bigint() - start
  for (const result of results) assert.deepEqual(result, expected)
  return Number(elapsed) / 1000 / count
}

async function compare(operation: string, workload: Workload) {
  const samples = []
  for (let pair = 0; pair <= 7; pair++) {
    const reversed = pair % 2 === 1
    const first = await batch(reversed ? views.explicit : views.inherited, workload)
    const second = await batch(reversed ? views.inherited : views.explicit, workload)
    if (pair === 0) continue
    samples.push(
      reversed ? { explicit: first, inherited: second } : { inherited: first, explicit: second },
    )
  }
  const row = { operation, count: workload.count, unit: 'us/op', samples }
  process.stdout.write(`${JSON.stringify(row)}\n`)
}

await compare('read', {
  count: 1000,
  expected: new Uint8Array([65]),
  run: (view) => view.fs.readFile(file),
})
await compare('price', {
  count: 100,
  expected: { code: 0, output: [{ type: 'text', text: '42' }], status: 'exited' },
  run: (view) => view.js.exec(tool),
})
