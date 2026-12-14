/**
 * Compare public SDK examples from the repository root:
 * node specs/core/003-files/dst/parity.ts <zig-example-files> <rust-example-files>
 * @module
 */
import * as assert from 'node:assert/strict'
import * as child from 'node:child_process'

const [, , zig, rust] = process.argv
assert.ok(zig, 'Pass the example-files executable from zig build examples --verbose.')
assert.ok(rust, 'Pass the files executable from cargo build --example files.')

// Three UTF-8 bytes and LF precede 19. The stale 20 must leave both lines intact.
const expected = 'M2 /work/a:2:4-6 no-match=true denied=true unlinked="猫\\n19\\n"'
const typescript = ['--import', './bindings/ts/scripts/resolve.ts', 'bindings/ts/examples/patch.ts']
const lines = [transcript(zig), transcript(rust), transcript(process.execPath, typescript)]
assert.deepEqual(lines, [expected, expected, expected])
console.log(`differential (3): ${lines[0]}`)

function transcript(command: string, args: readonly string[] = []) {
  const output = child.execFileSync(command, args, { encoding: 'utf8', timeout: 30_000 })
  const lines = output.split('\n').filter((line) => line.startsWith('M2 '))
  assert.equal(lines.length, 1, `Expected one M2 line from ${command}.`)
  return lines[0]
}
