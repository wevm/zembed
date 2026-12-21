/**
 * Stop a hung build script at the fuel of the cell that started it.
 * @module
 */
import { Sandbox } from 'zembed'
import { javascript, sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [javascript(), sh()] })

// Each script borrows half the fuel its cell holds, so the hung build stops at its loan
// and the cell keeps the rest for the lint.
const result = await sandbox.js.exec(
  `
  const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
  const lint = await tools.sh.exec('echo clean')
  text(build + ' ' + lint.stdout)
`,
  { limits: { fuel: 2_000_000 } },
)
console.log(result.output) // [{ type: 'text', text: 'Limit clean\n' }]
