/** @module Check UTF-8 errors and surrogate handling. */
import { wpt } from '../harness/wpt.mjs'

export function encoding(check) {
  wpt(check, 'encoding/textdecoder-fatal', 35)
  wpt(check, 'encoding/api-surrogates-utf8', 6)
}
