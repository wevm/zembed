/**
 * Inspect a script before it runs, to run it here only when every command can.
 * @module
 */
import { Runtime } from 'zembed'
import { fs, sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [fs(), sh()],
})

// No command runs. `deploy` is unknown here, so the whole script belongs elsewhere.
const report = await runtime.sh.inspect('grep -c ERROR app.log && deploy --env prod')
const kinds = report.commands.map((command) => command.kind)
console.log(kinds, report.runnable) // [ 'utility', 'unknown' ] false
