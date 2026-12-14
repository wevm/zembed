/** @module Check numeric format conversions. */

export function util(check) {
  check(`const { format } = require('util')
    text(['42.0', -0, '', Symbol(), Infinity].map(x => format('%d', x)))`,
    '["42","-0","0","NaN","Infinity"]')
}
