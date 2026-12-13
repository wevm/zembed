/** @module Check Buffer operations and split UTF-8 decoding. */
import { comparisons } from '../harness/node.mjs'

export function buffer(check) {
  comparisons(check, 'buffer-compare', 17)
  comparisons(check, 'buffer-indexof', 65)
  comparisons(check, 'buffer-isencoding', 24)
  check(`const { StringDecoder } = require('string_decoder')
    const bytes = Buffer.from('𤭢')
    for (let i = 1; i < 4; i++) {
      const d = new StringDecoder('utf-8')
      if (d.write(bytes.subarray(0,i)) !== '') throw Error('early')
      if (d.end(bytes.subarray(i)) !== '𤭢') throw Error('split ' + i)
    }
    text(bytes.toString('hex'))`, 'f0a4ada2')
}
