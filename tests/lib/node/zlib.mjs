/** @module Check gzip decoding. */

export function zlib(check) {
  check(`const { gunzipSync } = require('zlib')
    const hex = '1f8b0800000000000003cb48cdc9c9070086a6103605000000'
    text(gunzipSync(require('buffer').Buffer.from(hex, 'hex')).toString())`, 'hello')
}
