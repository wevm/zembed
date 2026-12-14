/** Compare the default interpreter with explicit registration. @module */
import { Os } from 'zembed'
import { Os as Lite } from 'zembed/lite'
import { javascript } from 'zembed/programs'

await using os = await Os.create()

const result = await os.js.exec({ source: 'text(6 * 7)' })

console.log(result.output)

await using selected = await Lite.create({
  programs: [javascript({ tools: { price: () => 21 } })],
})

const total = await selected.js.exec({ source: 'text(2 * await tools.price())' })

console.log(total.output)
