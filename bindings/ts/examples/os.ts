/** Call one tool from the host and a fresh guest. @module */
import { Runtime } from 'zembed'
import { tool } from 'zembed/tools'

await using runtime = await Runtime.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

console.log(await runtime.market.price()) // 21
const result = await runtime.js.exec('const n: number = await tools.market.price(); text(2 * n)')
console.log(result.output)

// Give the child only JavaScript. Its value stays in its receipt.
const nested = await runtime.js.exec(`
  const child = await tools.js.exec('6 * 7', { tools: ['js'] })
  return child.value
`)
if (nested.status !== 'ok') throw new Error(`The cell ended ${nested.status}.`)
console.log(nested.value) // 42
