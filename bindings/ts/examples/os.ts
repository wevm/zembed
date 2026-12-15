/** Call one tool from the host and a fresh guest. @module */
import { Sandbox } from 'zembed'
import { tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  tools: [tool({ name: 'market', actions: { price: () => 21 } })],
})

console.log(await sandbox.market.price()) // 21
const result = await sandbox.js.exec('const n: number = await sandbox.market.price(); text(2 * n)')
console.log(result.output)

// Give the child only JavaScript. Its output stays in its receipt.
const nested = await sandbox.js.exec(`
  const child = await sandbox.js.exec('text(6 * 7)', { tools: ['js'] })
  text(child.output[0].text)
`)
console.log(nested.output)
