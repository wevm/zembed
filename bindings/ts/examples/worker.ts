/** One SQLite database per authenticated workspace, shared by all owners. @module */
import type { DatabaseSync } from 'node:sqlite'
import { Mount } from 'zembed'

/** This example serves a single workspace for its entire lifetime. */
export const binding: Mount.Binding = Object.freeze({
  incarnation: 'first',
  provider: 'sqlite',
  tenant: 'demo',
  workspace: 'docs',
})

/** Observable boundaries for the crash harness. */
export type Point = 'before' | 'intent' | 'published' | 'staged'

function transaction<T>(db: DatabaseSync, apply: () => T): T {
  db.exec('BEGIN IMMEDIATE')

  try {
    const result = apply()
    db.exec('COMMIT')

    return result
  } catch (error) {
    db.exec('ROLLBACK')
    throw error
  }
}

// Positive revisions identify replies. NULL marks an intent without an outcome.
const failure = { conflict: 0, 'not-found': -1 } as const

function listing(db: DatabaseSync, options: { limit: number; path: string }) {
  const { limit, path } = options
  const names = new Map<string, Buffer>()
  const prefix = `${path}/`
  let size = 0

  // In UTF-8 order, '0' follows '/'. A null blob keeps a removed file's revision only.
  const rows = db.prepare('SELECT path FROM files WHERE path>=? AND path<? AND bytes IS NOT NULL')
  for (const row of rows.iterate(prefix, `${path}0`)) {
    const name = String(row.path).slice(prefix.length).split('/', 1)[0]!
    if (name.startsWith('.') || names.has(name)) continue

    const bytes = Buffer.from(name)
    if (bytes.some((byte) => byte < 32 || byte === 127)) throw new Mount.MountError('invalid')

    size += bytes.length + 1
    if (size > Math.min(limit, 65536)) throw new Mount.MountError('limit')

    names.set(name, bytes)
  }

  const bytes = new Uint8Array(size)
  let offset = 0
  for (const name of [...names.values()].sort(Buffer.compare)) {
    bytes.set(name, offset)
    offset += name.length
    bytes[offset++] = 10
  }

  return bytes
}

function prepareReply(
  db: DatabaseSync,
  options: { epoch: number; limit: number; request: Mount.Request },
): Mount.Reply | keyof typeof failure {
  const { epoch, limit, request } = options
  if (request.op === 'list')
    return { bytes: listing(db, { limit, path: request.path }), revision: epoch }

  // Commit the receipt before reporting a missing read or a lost create race.
  const row = db.prepare('SELECT * FROM files WHERE path=?').get(request.path)
  if (request.op === 'read' && row?.bytes == null) return 'not-found'
  if (request.op === 'create' && row?.bytes != null) return 'conflict'

  const bytes = row?.bytes as Uint8Array | null | undefined
  const revision = Number(row?.revision ?? 0)
  if (request.op === 'read') return { bytes: bytes!, revision }

  if (request.op === 'remove' || request.op === 'replace') {
    if (revision !== request.expectedRevision) throw new Mount.MountError('conflict')
    if (bytes == null) throw new Mount.MountError('not-found')
  }
  if (revision >= 0xffffffff) throw new Mount.MountError('limit')
  if (request.op === 'remove') return { bytes: new Uint8Array(), revision: revision + 1 }

  const prefix = request.op === 'append' && bytes ? bytes : new Uint8Array()
  const next = new Uint8Array(prefix.length + request.bytes.length)
  next.set(prefix)
  next.set(request.bytes, prefix.length)

  return { bytes: next, revision: revision + 1 }
}

function admit(db: DatabaseSync, options: { epoch: number; request: Mount.Request }) {
  const { epoch, request } = options
  const owner = db.prepare('SELECT * FROM owner WHERE epoch=?').get(epoch)
  if (!owner) throw new Mount.MountError('fenced')

  const flags = Number(owner.writable)
  if (request.op === 'list') {
    if (!(flags & 8)) throw new Mount.MountError('denied')
  } else if (request.op !== 'read' && !(flags & 1)) throw new Mount.MountError('denied')
  if (request.op === 'remove' && !(flags & 4)) throw new Mount.MountError('denied')

  const limit = Number(owner.cap)
  if (request.bytes.length > limit) throw new Mount.MountError('limit')

  return limit
}

/** Open the authoritative journal. The caller owns the database connection. */
export function worker(
  db: DatabaseSync,
  checkpoint?: (point: Point, id: string) => void,
): Mount.Worker {
  db.exec(`
    CREATE TABLE IF NOT EXISTS owner(epoch INTEGER, writable INTEGER, cap INTEGER);
    INSERT INTO owner SELECT 0,0,0 WHERE NOT EXISTS(SELECT 1 FROM owner);
    CREATE TABLE IF NOT EXISTS files(path TEXT PRIMARY KEY, bytes BLOB, revision INTEGER);
    CREATE TABLE IF NOT EXISTS journal(id TEXT PRIMARY KEY, input TEXT, bytes BLOB, revision INTEGER);
    CREATE INDEX IF NOT EXISTS pending ON journal(json_extract(input,'$[0]'))
      WHERE revision IS NULL AND json_extract(input,'$[1]') NOT IN ('read','list');
  `)

  return {
    binding: () => binding,

    claim(expected, grants) {
      if (
        !grants.read ||
        expected.tenant !== binding.tenant ||
        expected.provider !== binding.provider ||
        expected.workspace !== binding.workspace ||
        expected.incarnation !== binding.incarnation
      )
        throw new Mount.MountError('denied')

      // Preserve the original writable bit for existing workspaces.
      const flags = Number(!!grants.write) | (grants.remove ? 4 : 0) | (grants.list ? 8 : 0)
      const row = db
        .prepare(
          'UPDATE owner SET epoch=epoch+1,writable=?,cap=? WHERE epoch<4294967295 RETURNING epoch',
        )
        .get(flags, grants.maxBytes)
      if (!row) throw new Mount.MountError('limit')

      return Number(row.epoch)
    },

    execute(epoch, request) {
      const { bytes, expectedRevision, id, op, path } = request
      const mutation = op !== 'read' && op !== 'list'
      const input = JSON.stringify([
        path,
        op,
        expectedRevision,
        Buffer.from(bytes).toString('base64'),
      ])

      checkpoint?.('before', id)
      const saved = transaction(db, () => {
        const limit = admit(db, { epoch, request })
        const row = db.prepare('SELECT * FROM journal WHERE id=?').get(id)
        if (row) {
          if (row.input !== input || row.revision === failure.conflict)
            throw new Mount.MountError('conflict')
          if (row.revision === failure['not-found']) throw new Mount.MountError('not-found')
          if (row.revision === null) throw new Mount.MountError('uncertain')

          const data = new Uint8Array(row.bytes as Uint8Array)
          if (data.length > limit) throw new Mount.MountError('limit')

          return { bytes: data, revision: Number(row.revision) }
        }

        // A takeover cannot resolve a pending mutation by choosing a new effect id.
        if (
          mutation &&
          db
            .prepare(`
              SELECT 1 FROM journal WHERE revision IS NULL
                AND json_extract(input,'$[1]') NOT IN ('read','list')
                AND json_extract(input,'$[0]')=?
            `)
            .get(path)
        )
          throw new Mount.MountError('uncertain')

        const next = prepareReply(db, { epoch, limit, request })
        if (typeof next === 'string') {
          db.prepare('INSERT INTO journal(id,input,revision) VALUES(?,?,?)').run(
            id,
            input,
            failure[next],
          )
          return next
        }
        if (next.bytes.length > limit) throw new Mount.MountError('limit')

        db.prepare('INSERT INTO journal(id,input) VALUES(?,?)').run(id, input)
      })

      if (typeof saved === 'string') {
        checkpoint?.('published', id)
        throw new Mount.MountError(saved)
      }
      if (saved) return saved

      // Another owner can claim the workspace between the intent and the commit.
      checkpoint?.('intent', id)
      const reply = transaction(db, () => {
        const limit = admit(db, { epoch, request })
        const next = prepareReply(db, { epoch, limit, request })
        if (typeof next === 'string') {
          db.prepare('UPDATE journal SET revision=? WHERE id=?').run(failure[next], id)
          return next
        }
        if (next.bytes.length > limit) throw new Mount.MountError('limit')

        if (mutation)
          db.prepare('INSERT OR REPLACE INTO files VALUES(?,?,?)').run(
            path,
            op === 'remove' ? null : next.bytes,
            next.revision,
          )

        checkpoint?.('staged', id)
        db.prepare('UPDATE journal SET bytes=?,revision=? WHERE id=?').run(
          next.bytes,
          next.revision,
          id,
        )

        return next
      })

      checkpoint?.('published', id)
      if (typeof reply === 'string') throw new Mount.MountError(reply)

      return reply
    },

    supportsCreate: true,
  }
}
