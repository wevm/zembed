/** @module Exercise the URL branches of WPT without a document or network. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import { wpt } from '../harness/wpt.mjs'

function vectors(name) {
  const file = new URL(`../fixtures/wpt/url/resources/${name}.json`, import.meta.url)
  const data = JSON.parse(fs.readFileSync(file, 'utf8'))
  if (name === 'setters_tests') {
    return Object.entries(data).filter(([key]) => key !== 'comment').flatMap(([key, rows]) =>
      rows.map(row => [row.href, null, row.expected, key, row.new_value]))
  }
  const rows = data.filter(row => typeof row !== 'string')
  if (name.startsWith('urltestdata')) {
    return rows.map(({ input, base, comment, relativeTo, failure, ...fields }) =>
      [input, base, failure ? null : fields])
  }
  return rows.filter(row => name !== 'IdnaTestV2' || row.input !== '').map(({ input, output }) =>
    [`https://${input}/x`, null, output === null ? null : {
      host: output, hostname: output, pathname: '/x', href: `https://${output}/x`,
    }])
}

// Only constructor TypeErrors count as expected rejections. Setter errors fail the cell.
function run([input, base, fields, key, value]) {
  let url
  try { url = base === null ? new URL(input) : new URL(input, base) }
  catch (error) {
    if (error.constructor !== TypeError) throw error
    return fields === null ? null : 'rejected'
  }
  if (fields === null) return 'accepted'
  if (key) url[key] = value
  for (const field of Object.keys(fields)) {
    const actual = field === 'searchParams' ? url.searchParams.toString() : url[field]
    if (actual !== fields[field]) return field
  }
  return null
}

export function url(check) {
  wpt(check, 'url/urlsearchparams-getall', 2)
  wpt(check, 'url/urlsearchparams-set', 2)
  wpt(check, 'url/urlsearchparams-sort', 17)
  wpt(check, 'url/urlsearchparams-delete', 8)
  check(`text(['data:a  #b', 'data:a  ?b', 'data:a  b', 'data:a  '].map(s => new URL(s).href))`,
    '["data:a %20#b","data:a %20?b","data:a  b","data:a"]')

  for (const [name, count] of Object.entries({
    urltestdata: 987, 'urltestdata-javascript-only': 3, setters_tests: 284,
    toascii: 87, IdnaTestV2: 2675,
  })) {
    const rows = vectors(name)
    assert.equal(rows.length, count, name)
    for (let i = 0; i < rows.length; i += 12) {
      const batch = rows.slice(i, i + 12)
      const expected = Array(batch.length).fill(null)
      check(`// ${name} ${i}\ntext(${JSON.stringify(batch)}.map(${run}))`, JSON.stringify(expected))
    }
    process.stderr.write(`${name}: ${count} passed\n`)
  }
}
