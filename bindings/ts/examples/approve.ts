/** Answer a synchronous call that the runtime does not supply, while the cell waits inside it. @module */
import { Runtime } from 'zembed'
import { javascript, tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [
    javascript({ lib: ['web'] }),
    tool({ name: 'ledger', sync: true, actions: { total: () => 42 } }),
  ],
})

// The guest reads the approval without `await`, so the cell stops inside the call.
const cell = runtime.js.spawn(`
  const approved = tools.ledger.approve('coffee')
  text(approved ? tools.ledger.total() : 0)
`)
const call = cell.state.pending[0]!

// The answer returns from the call at the same point.
const state = cell.resolve({ id: call.id, value: true })
console.log(state.events) // [{ type: 'text', text: '42' }]
cell.close()
