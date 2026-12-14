/** @module Check the Web Crypto digest against the SHA-256 vector shared with Node. */
export function crypto(check, sha256) {
  check(`const bytes = new TextEncoder().encode('abc')
    text(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)).toHex())`, sha256)
}
