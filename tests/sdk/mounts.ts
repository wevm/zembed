/** Compare the public live mount examples without normalizing any bytes. @module */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'

const expected = 'saved AB, current ABC, fenced, denied\n'
for (const [program, ...args] of [
  ['zig-out/bin/example-mounts'],
  ['target/debug/examples/mounts'],
  [process.execPath, '--import', './bindings/ts/scripts/resolve.ts', 'bindings/ts/examples/mount.ts'],
] as const) {
  const result = child.execFileSync(program, args, { encoding: 'utf8', timeout: 30_000 })
  assert.equal(result, expected, program)
}
