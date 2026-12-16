/** @module Resume a custom closure on another target and reject a different host contract. */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'

const [, , native, wasm, changed, sdk] = process.argv
const portable = [process.execPath, '--no-warnings', import.meta.dirname + '/check.mjs', native, wasm]
function run(program, command, input) {
  const [file, ...args] = program
  return child.execFileSync(file, [...args, command], { input, timeout: 20_000 })
}

for (const [from, to] of [[[native], portable], [portable, [native]]]) {
  const snapshot = run(from, 'save')
  const paused = run(to, 'answer', snapshot)
  for (let branch = 0; branch < 2; branch++) {
    // Five initially, seven before the call, thirty from the host and 10,000 increments.
    assert.deepEqual(JSON.parse(run(from, 'finish', paused)), {
      calls: [],
      output: [{ type: 'text', text: '10042' }],
    })
  }
  const wrong = child.spawnSync(changed, ['answer'], { input: snapshot, timeout: 20_000 })
  assert.equal(wrong.status, 1)
  // Another image wrote these intact bytes, so the refusal names a stale snapshot.
  assert.match(wrong.stderr.toString(), /error: StaleSnapshot/)
}

// Five initially and seven from the script. The default sandbox installs the filesystem.
assert.equal(child.execFileSync(sdk, { timeout: 20_000 }).toString(), '12')
