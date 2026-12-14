/** Run one script with the default sandbox. @module */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
const result = await sandbox.js.exec({ source: 'text(6 * 7)' })
console.log(result.status, result.output)
