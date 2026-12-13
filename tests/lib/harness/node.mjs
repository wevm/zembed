/** @module Count Node fixture comparisons without trusting the guest assert module. */
import * as fs from 'node:fs'

export let comparisonsRun = 0

export function comparisons(check, name, count, exercise = '') {
  const file = new URL(`../fixtures/node/test/parallel/test-${name}.js`, import.meta.url)
  check(`// ${name}
    const path = require('path')
    let count = 0
    const assert = { strictEqual(actual, expected) {
      if (!Object.is(actual, expected)) throw Error(JSON.stringify({count, actual, expected}))
      count++
    } };
    ${fs.readFileSync(file, 'utf8')}
    ${exercise}
    text(count)`, String(count))
  comparisonsRun += count
}
