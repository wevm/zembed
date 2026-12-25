/** Run one script with the default runtime. @module */
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
// The script's last expression is its value.
const result = await runtime.js.exec('6 * 7')
if (result.status !== 'ok') throw new Error(`The cell ended ${result.status}.`)
console.log(result.value) // 42
