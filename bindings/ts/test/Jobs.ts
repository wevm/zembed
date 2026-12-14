/** Start a shell in a private package before its direct scheduler arrives. @module */
import * as Assert from 'node:assert/strict'
import * as Fs from 'node:fs'
import { Os } from 'zembed/lite'
import { sh } from 'zembed/programs'

await using os = await Os.create({ programs: [sh()] })
const view = os.scope({ programs: ['sh', 'echo'] })
Assert.deepEqual(view.capabilities.commands, ['echo'])
const shell = await view.sh.exec({ source: 'echo shell' })
Assert.equal(new TextDecoder().decode(shell.stdout), 'shell\n')
Assert.throws(() => view.command.spawn({ name: 'cat' }), new Os.HostError('denied'))
const request = { args: ['direct'], name: 'echo' }
Assert.throws(() => view.command.spawn(request), new Os.HostError('unsupported'))
Fs.copyFileSync(process.argv[2]!, 'src/internal/zembed-jobs.wasm')
const result = await view.command.spawn(request).wait()
Assert.equal(result.status, 'exited')
Assert.equal(new TextDecoder().decode(result.stdout), 'direct\n')
