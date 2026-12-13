/** @module Exercise the URL branches of WPT without a document or network. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'

function vectors(name) {
  const file = new URL(`./url/${name}.json`, import.meta.url)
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

export function urls(check) {
  const file = new URL('./url/departures.json', import.meta.url)
  const departures = JSON.parse(fs.readFileSync(file, 'utf8'))
  let failures = 0
  for (const [name, count] of Object.entries({
    urltestdata: 987, 'urltestdata-javascript-only': 3, setters_tests: 284,
    toascii: 87, IdnaTestV2: 2675,
  })) {
    const rows = vectors(name)
    assert.equal(rows.length, count, name)
    const known = departures[name]
    for (const id of Object.keys(known)) assert.ok(Number(id) < count)
    for (let i = 0; i < rows.length; i += 12) {
      const batch = rows.slice(i, i + 12)
      const expected = batch.map((_, j) => known[i + j] ?? null)
      check(`// ${name} ${i}\ntext(${JSON.stringify(batch)}.map(${run}))`, JSON.stringify(expected))
    }
    process.stderr.write(`${name}: ${Object.keys(known).length}/${count} known failures\n`)
    failures += Object.keys(known).length
  }
  return failures
}
