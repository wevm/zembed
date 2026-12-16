/** Let the sandbox run its own tools and answer only the calls the harness owns. @module */
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'weather', actions: { today: () => 'sunny' } })],
})

// The sandbox supplies `weather`, so the loop runs it. `approve` reaches the harness.
const cell = sandbox.js.spawn(`
  const sky = await tools.weather.today()
  const ok = await tools.approve({ plan: 'picnic', sky })
  text(ok ? 'picnic is on' : 'stay in')`)

for await (const state of cell) {
  for (const call of state.pending) {
    console.log(call) // { id: 2, input: { plan: 'picnic', sky: 'sunny' }, name: 'approve', type: 'tool' }
    cell.resolve({ id: call.id, value: true })
  }
}

// { logs: [], output: [{ text: 'picnic is on', type: 'text' }], status: 'ok', stored: {} }
console.log(cell.result)
