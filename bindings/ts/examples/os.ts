/** Call one program from the host and a fresh guest. @module */
import { Sandbox } from 'zembed'
import { program } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  programs: [program({ name: 'market', actions: { price: () => 21 } })],
})

console.log(await sandbox.market.price()) // 21
const result = await sandbox.js.exec({
  source: 'const n: number = await sandbox.market.price(); text(2 * n)',
})
console.log(result.output)
