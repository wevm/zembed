/** Let a script fetch a price through one registered transport. @module */
import { Sandbox } from 'zembed'
import { javascript, network } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  permissions: { net: ['api.example.org'] },
  tools: [
    javascript({ lib: ['web'] }),
    // A local transport. Pass `fetch` to reach the real host.
    network({ transport: async () => new Response('21') }),
  ],
})

// Each hop, including every redirect, passes the grant before the transport sees it.
const result = await sandbox.js.exec(`
  const price = await (await fetch('https://api.example.org/price')).text()
  text(2 * Number(price))
`)
console.log(result.output) // [{ type: 'text', text: '42' }]
