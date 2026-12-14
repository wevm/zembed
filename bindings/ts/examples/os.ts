/** Give a fresh JavaScript module access to one host call. @module */
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

const os = await Os.create({
  permissions: { run: ['js'], tools: ['price'] },
  programs: [javascript({ tools: { price: () => 21 } })],
})
try {
  const result = await os.js.exec({ source: 'text(2 * await tools.price())' })
  console.log(result.output)
} finally {
  await os.close()
}
