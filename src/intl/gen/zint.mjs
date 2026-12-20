// Writes one Intl table file (src/intl/data.zig reads it in place).
//
// Layout, little-endian:
//   0   magic "ZINT"
//   4   u16 format version (1)
//   6   u16 kind: 0 the locale tables, 1 one locale's number and plural data
//   8   [8]u8 ICU version, 16 [8]u8 CLDR version, 24 [16]u8 tag, zero padded ASCII
//   40  [32]u8 SHA-256 of every byte from 96 on
//   72  u32 string count, 76 u32 offset of the string ends (u32 per string, plus one)
//   80  u32 offset of the string pool (UTF-8)
//   84  u32 table count, 88 u32 offset of the table directory, 92 u32 reserved
//   96  the directory: per table u16 id, u16 columns, u32 cells, u32 offset of its u16 cells
// A cell holds a string id or a small number, as each table defines. String 0 is "".
import { createHash } from 'node:crypto'

export const version = 1

/** A table file under construction: intern strings, add tables, then encode. */
export function create(options) {
  const strings = new Map([['', 0]])
  const tables = []
  return {
    str(s) {
      if (typeof s !== 'string') throw Error('not a string: ' + s)
      if (!strings.has(s)) strings.set(s, strings.size)
      if (strings.size > 0xffff) throw Error('more than 65,535 strings in ' + options.tag)
      return strings.get(s)
    },
    table(id, columns, cells) {
      if (cells.length % columns !== 0) throw Error('ragged table ' + id)
      for (const c of cells) if (!Number.isInteger(c) || c < 0 || c > 0xffff) throw Error('cell ' + c)
      tables.push({ id, columns, cells })
    },
    encode() {
      const pool = Buffer.concat([...strings.keys()].map((s) => Buffer.from(s, 'utf8')))
      const header = 96
      const directory = tables.length * 12
      const endsAt = header + directory
      const endsLen = (strings.size + 1) * 4
      const poolAt = endsAt + endsLen
      let cellsAt = poolAt + pool.length
      cellsAt += cellsAt & 1
      const size = cellsAt + tables.reduce((n, t) => n + t.cells.length * 2, 0)
      const out = Buffer.alloc(size)
      out.write('ZINT', 0, 'latin1')
      out.writeUInt16LE(version, 4)
      out.writeUInt16LE(options.kind, 6)
      out.write(options.icu, 8, 8, 'latin1')
      out.write(options.cldr, 16, 8, 'latin1')
      out.write(options.tag, 24, 16, 'latin1')
      out.writeUInt32LE(strings.size, 72)
      out.writeUInt32LE(endsAt, 76)
      out.writeUInt32LE(poolAt, 80)
      out.writeUInt32LE(tables.length, 84)
      out.writeUInt32LE(header, 88)
      let end = 0
      let i = 0
      out.writeUInt32LE(0, endsAt)
      for (const s of strings.keys()) {
        end += Buffer.byteLength(s, 'utf8')
        i += 1
        out.writeUInt32LE(end, endsAt + i * 4)
      }
      pool.copy(out, poolAt)
      let at = cellsAt
      tables.forEach((t, k) => {
        const d = header + k * 12
        out.writeUInt16LE(t.id, d)
        out.writeUInt16LE(t.columns, d + 2)
        out.writeUInt32LE(t.cells.length, d + 4)
        out.writeUInt32LE(at, d + 8)
        for (const c of t.cells) {
          out.writeUInt16LE(c, at)
          at += 2
        }
      })
      createHash('sha256').update(out.subarray(header)).digest().copy(out, 40)
      return out
    },
  }
}
