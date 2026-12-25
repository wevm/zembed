/** Let a script fetch a price through one registered transport, then replay its receipt. @module */
import { Runtime } from 'zembed'
import { memory } from 'zembed/stores'
import { javascript, network } from 'zembed/tools'

let sent = 0
await using runtime = await Runtime.create({
  permissions: { net: ['api.example.org'] },
  store: memory(),
  tools: [
    javascript({ lib: ['web'] }),
    // A local transport. Pass `fetch` to reach the real host.
    network({ transport: async () => (sent++, new Response('21')) }),
  ],
})

// Each hop, including every redirect, passes the grant before the transport sees it.
const job = `
  const price = await (await fetch('https://api.example.org/price')).text()
  text(2 * Number(price))
`
const result = await runtime.js.exec(job, { id: 'quote-1' })
console.log(result.output) // [{ type: 'text', text: '42' }]

// A rerun under the same name reads the saved reply from the store.
await runtime.js.exec(job, { id: 'quote-1' })
console.log(sent) // 1

// Only a reply an earlier owner lost waits for reconciliation, and this store holds none.
console.log(await runtime.net.uncertain()) // []
