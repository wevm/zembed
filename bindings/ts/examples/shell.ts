/**
 * Count the errors in a log with a shell pipeline on the private files.
 * @module
 */
import { Runtime } from 'zembed'
import { sh } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [sh()],
})

// The shell and its utilities run in the runtime. No command reaches the host.
const result = await runtime.sh.exec('grep ERROR app.log | sort > errors.txt; wc -l < errors.txt')
console.log(result) // { exitCode: 0, stderr: '', stdout: '2\n' }
