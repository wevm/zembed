/** Let the runtime run its own tools and answer only the calls the harness owns. @module */
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'weather', actions: { today: () => 'sunny' } })],
})

// The runtime supplies `weather`, so the loop runs it. `approve` reaches the harness.
const cell = runtime.js.spawn(`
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
