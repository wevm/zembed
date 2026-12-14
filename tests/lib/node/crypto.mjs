/** @module Check HMAC vectors and incremental hashes. */
import { comparisons } from '../harness/node.mjs'

export function crypto(check, sha256) {
  comparisons(check, 'crypto-hmac', 33, `const { createHmac } = require('crypto')
    for (const row of [...wikipedia, ...rfc4231]) {
      for (const hash of Object.keys(row.hmac)) {
        if (hash === 'sha224') continue
        const hex = createHmac(hash, row.key).update(row.data).digest('hex')
        assert.strictEqual(row.truncate ? hex.slice(0, 32) : hex, row.hmac[hash])
      }
    }`)
  check(`text(require('crypto').createHmac('sha1', 'Node')
    .update('some data').update('to hmac').digest('hex'))`,
    '19fd6e1ba73d9ed2224dd5094a71babe85d9a892')
  check(`text(require('crypto').createHash('sha256').update('a').update('bc').digest('hex'))`,
    sha256)
}
