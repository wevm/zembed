/** Call one tool from the shell, Python and JavaScript, on the files they share. @module */
import { Runtime } from 'zembed'
import { python, sh, tool } from 'zembed/tools'

const price = (item: unknown) => (item === 'tea' ? 21 : 4)
await using runtime = await Runtime.create({
  tools: [python(), sh(), tool({ actions: { price }, name: 'market' })],
})

// Each script adds a price to the total in the shared file.
await runtime.sh.exec('market.price tea > total.txt')
await runtime.py.exec(`
total = int(open("total.txt").read()) + tools.market.price("milk")
open("total.txt", "w").write(str(total))
`)
const result = await runtime.js.exec(`
  const total = await tools.fs.readFile('total.txt', 'utf8')
  text(Number(total) + (await tools.market.price('tea')))
`)
console.log(result.output) // [{ type: 'text', text: '46' }]
