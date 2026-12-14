/** @module Check multi-character separators and duplicate keys. */

export function querystring(check) {
  check(`const qs = require('querystring')
    const values = []
    for (const [sep, eq, input] of [['&&', '=>', 'foo=>bar&&bar=>baz'],
      [', ', '==>', 'foo==>bar, bar==>baz']]) {
      const parsed = qs.parse(input, sep, eq)
      if (Object.getPrototypeOf(parsed) !== null) throw Error('query prototype')
      values.push(parsed, qs.stringify({foo:'bar',bar:'baz'}, sep, eq))
    }
    text(values)`, JSON.stringify([
      {foo:'bar',bar:'baz'}, 'foo=>bar&&bar=>baz', {foo:'bar',bar:'baz'}, 'foo==>bar, bar==>baz',
    ]))
  check(`const qs = require('node:querystring')
    const pairs = qs.parse('foo=bar&foo=quux&foo%3Dbaz=bar&foo=baz=bar')
    text([pairs.foo, pairs['foo=baz'], qs.stringify(pairs)])`,
    '[["bar","quux","baz=bar"],"bar","foo=bar&foo=quux&foo=baz%3Dbar&foo%3Dbaz=bar"]')
}
