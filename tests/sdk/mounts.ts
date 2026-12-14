/** Compare the public live mount examples without normalizing any bytes. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'

// Two calls lose the create race, three create and write, nine mix commands and two append.
const expected =
  'saved AB, current ABC, fenced, denied\nBabBabc\nBabcP\nBabcd@10, 4 claims, 16 calls\n'
for (const [program, ...args] of [
  ['zig-out/bin/example-mounts'],
  ['target/debug/examples/mounts'],
  [process.execPath, '--import', './bindings/ts/scripts/resolve.ts', 'bindings/ts/examples/mount.ts'],
] as const) {
  const result = child.execFileSync(program, args, { encoding: 'utf8', timeout: 30_000 })
  assert.equal(result, expected, program)
}
