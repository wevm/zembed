/** @module Derive URL character classes relative to the realm's Unicode 17 JS builtins. */
import * as assert from 'node:assert/strict'
import * as crypto from 'node:crypto'
import * as fs from 'node:fs'
import * as path from 'node:path'

assert.equal(process.versions.unicode, '17.0')
const dir = process.argv[2]
const limit = 0x110000
const char = String.fromCodePoint
const hashes = {
  DerivedBidiClass: 'd9e23222522551348ea1ccfbb4f62efbf98982afb95840f8959c08ed992c5607',
  DerivedCombiningClass: 'ef6b2611cfb660dba3f6b458b9eb4b05f44ed2417302ee7749d7f0f348793121',
  DerivedGeneralCategory: 'd6b151d2d40ee9b1876d26f417980f45ffae47b6055ccf7203cb31f07a030f94',
  DerivedJoiningType: 'e2408ff2c92b175b0f7bf62c989bbb54c7b077528fe31f8d69b96fa09e7d61ed',
  IdnaMappingTable: 'a03b1eb38032268c696406a83f0972d6a815acd2c8d4151d42ec0fda70ffced1',
}

function each(file, visit) {
  const data = fs.readFileSync(path.join(dir, file + '.txt'), 'utf8')
  assert.equal(crypto.hash('sha256', data), hashes[file], file)
  for (const line of data.split('\n')) {
    if (!/^[0-9A-F]/.test(line)) continue
    const [range, kind, mapping] = line.split('#')[0].split(';').map(s => s.trim())
    const [start, end = start] = range.split('..').map(s => parseInt(s, 16))
    for (let n = start; n <= end; n++) visit(n, kind, mapping)
  }
}

// Low three bits classify direction, then joining type, virama and category Mark.
const flags = new Uint8Array(limit)
const direction = { L: 1, R: 2, AL: 2, AN: 3, EN: 4, NSM: 5, ES: 0, CS: 0, ET: 0, ON: 0, BN: 0 }
const joining = { L: 8, R: 16, D: 24, T: 32 }
each('DerivedBidiClass', (n, kind) => { flags[n] = direction[kind] ?? 6 })
each('DerivedJoiningType', (n, kind) => { flags[n] |= joining[kind] ?? 0 })
each('DerivedCombiningClass', (n, kind) => { if (kind === '9') flags[n] |= 64 })
each('DerivedGeneralCategory', (n, kind) => { if (kind.startsWith('M')) flags[n] |= 128 })
const exceptions = []
each('IdnaMappingTable', (n, kind, mapping) => {
  if (kind === 'ignored') return flags[n] = 15
  if (kind === 'disallowed') return flags[n] = 7
  if (kind !== 'mapped') return
  flags[n] = 23
  const s = char(n)
  const mapped = char(...mapping.split(' ').map(x => parseInt(x, 16)))
  if (mapped !== s.normalize('NFKC').toLowerCase().normalize('NFC')) exceptions.push(s + mapped)
})

// Intern blocks of 32. The realm can index the strings directly without heap setup.
function pack(values) {
  const blocks = new Map()
  const offsets = []
  for (let i = 0; i < values.length; i += 32) {
    const block = String.fromCharCode(...values.slice(i, i + 32))
    if (!blocks.has(block)) blocks.set(block, blocks.size)
    offsets.push(blocks.get(block))
  }
  return [[...blocks.keys()].join(''), offsets]
}

const [leaves, pages] = pack(flags)
const [middle, root] = pack(pages)
console.log('// Unicode 18.0.0. Regenerate with generate.mjs. See LICENSE-Unicode.')
for (const [name, data] of Object.entries({
  idnaRoot: String.fromCharCode(...root), idnaMiddle: middle, idnaLeaves: leaves,
  idnaExceptions: '|' + exceptions.join('|') + '|',
})) console.log(`const ${name} = ${JSON.stringify(data)};`)
