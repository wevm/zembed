/** Calculate a total with the machine's price tool. @module */
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})

const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
console.log(result.output)
