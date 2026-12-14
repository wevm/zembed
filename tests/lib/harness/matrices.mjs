/** @module Compare every two-byte input with Node, including incomplete UTF-8 prefixes. */
import * as buffer from 'node:buffer'

function pairs(start, api) {
  const results = []
  const decoder = new TextDecoder()
  for (let n = start; n < start + 128; n++) {
    const bytes = Uint8Array.of(n >> 8, n & 255)
    const first = decoder.decode(bytes.subarray(0, 1), { stream: true })
    results.push(first, decoder.decode(bytes.subarray(1)), decoder.decode(bytes))
    if (api) {
      const b = api.Buffer.from(bytes)
      results.push(api.isAscii(b), api.isUtf8(b), b.readUInt16BE(), b.readInt16LE())
      b.writeUInt16LE(n)
      results.push(b[0], b[1])
    }
  }
  return results
}

export function matrices(check, lib) {
  const node = lib === 'node'
  for (let i = 0; i < 65536; i += 128) {
    check(`// byte pair ${i}\ntext((${pairs})(${i}, ${node ? "require('buffer')" : 'null'}))`,
      JSON.stringify(pairs(i, node ? buffer : null)))
  }
}
