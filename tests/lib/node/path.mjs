/** @module Check POSIX normalization and extensions. */
import { comparisons } from '../harness/node.mjs'

export function path(check) {
  comparisons(check, 'path-normalize', 19)
  comparisons(check, 'path-extname', 42, `for (const [file, ext] of testPaths) {
    assert.strictEqual(path.posix.extname(file), ext)
  }`)
}
