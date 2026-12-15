/**
 * Build a runtime image from a setup script and start every cell of a sandbox from it.
 * @module
 */
import { Image, Sandbox } from 'zembed'
import { javascript } from 'zembed/tools'

// Setup runs once. Each cell starts from its result.
const image = await Image.build({
  scripts: [`globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)`],
})
await Image.validate(image)

await using sandbox = await Sandbox.create({ tools: [javascript({ image })] })
const result = await sandbox.js.exec('text(money(4200))')
console.log(result.output)
