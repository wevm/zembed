/** Run a private pipeline and remove sort from a child scope. @module */
import * as assert from 'node:assert/strict'
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [fs(), sh()] })
const source = "printf '[31,11]' | jq '.[]' | sort -n | cat"
const result = await os.sh.exec({ source })
assert.equal(new TextDecoder().decode(result.stdout), '11\n31\n')
assert.equal(result.exitCode, 0)

const view = os.scope({ programs: ['sh', 'printf', 'jq', 'cat'] })
await assert.rejects(view.sh.exec({ source }), new Os.HostError('denied'))
