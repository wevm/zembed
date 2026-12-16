/** Run one script with the default sandbox. @module */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
// The script's last expression is its value.
const result = await sandbox.js.exec('6 * 7')
if (result.status !== 'ok') throw new Error(`The cell ended ${result.status}.`)
console.log(result.value) // 42
