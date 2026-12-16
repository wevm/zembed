/**
 * Count the errors in a log with a shell pipeline on the private files.
 * @module
 */
import { Sandbox } from 'zembed'
import { sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/app.log': 'ok\nERROR disk\nok\nERROR net\n' },
  tools: [sh()],
})

// The shell and its utilities run in the sandbox. No command reaches the host.
const result = await sandbox.sh.exec('grep ERROR app.log | sort > errors.txt; wc -l < errors.txt')
console.log(result) // { exitCode: 0, stderr: '', stdout: '2\n' }
