/** A local storage experiment. No Sandbox engine or network service. @module */
import * as crypto from 'node:crypto'
import type * as Sandbox from './Sandbox.js'
import type * as Stores from './stores.js'

/** SHA-256 of exactly the bytes supplied, encoded as lowercase hex. */
export function digest(bytes: Uint8Array) {
  return crypto.hash('sha256', bytes)
}

const schema = `PRAGMA busy_timeout=5000; PRAGMA journal_mode=WAL; PRAGMA synchronous=FULL;
  CREATE TABLE IF NOT EXISTS heads(
    tenant TEXT, id TEXT, token TEXT, body BLOB, PRIMARY KEY(tenant,id));
  CREATE TABLE IF NOT EXISTS proofs(
    tenant TEXT, id TEXT, parent TEXT, digest TEXT, PRIMARY KEY(tenant,id,parent));
  CREATE TABLE IF NOT EXISTS blocks(
    tenant TEXT, id TEXT, digest TEXT, data BLOB, PRIMARY KEY(tenant,id,digest));`

/** One authenticated tenant per adapter. The caller owns the database connection. */
export function sqlite(
  db: Stores.sqlite.Database,
  options: Stores.sqlite.Options = {},
): Sandbox.Store {
  const tenant = 'tenant' in options ? options.tenant : ''
  if (typeof tenant !== 'string' || !tenant.isWellFormed()) throw new Error('invalid-tenant')
  if ('tenant' in options && !tenant) throw new Error('invalid-tenant')

  db.exec(schema)
  const head = db.prepare('SELECT token,body FROM heads WHERE tenant=? AND id=?')
  const proof = db.prepare('SELECT digest FROM proofs WHERE tenant=? AND id=? AND parent=?')
  const get = db.prepare('SELECT data FROM blocks WHERE tenant=? AND id=? AND digest=?')
  const put = db.prepare('INSERT INTO blocks VALUES (?,?,?,?) ON CONFLICT DO NOTHING')
  const install = db.prepare(`INSERT INTO heads VALUES (?,?,?,?)
    ON CONFLICT(tenant,id) DO UPDATE SET token=excluded.token,body=excluded.body`)
  const attest = db.prepare('INSERT INTO proofs VALUES (?,?,?,?)')
  // A two-transition window makes expiration reachable in a short run.
  const trim = db.prepare('DELETE FROM proofs WHERE tenant=? AND id=? AND parent=?')

  return {
    async load(id) {
      const row = head.get(tenant, id)
      if (!row) return null
      if (typeof row.token !== 'string' || !(row.body instanceof Uint8Array))
        throw new Error('invalid-head')
      return { head: row.body, token: row.token }
    },
    async readBlock(options) {
      const { id, digest: key } = options
      const bytes = get.get(tenant, id, key)?.data
      if (bytes === undefined) throw new Error('missing-block')
      if (!(bytes instanceof Uint8Array) || digest(bytes) !== key) throw new Error('corrupt-block')
      return bytes
    },
    async writeBlock(options) {
      const { id, data, digest: key } = options
      if (digest(data) !== key) throw new Error('corrupt-block')
      if (!put.run(tenant, id, key, data).changes) {
        const old = get.get(tenant, id, key)?.data
        if (!(old instanceof Uint8Array) || !Buffer.from(data).equals(old))
          throw new Error('corrupt-block')
      }
    },
    async compareExchange(options) {
      const { expected, head: bytes, id } = options
      if (expected !== null && !/^[1-9][0-9]{0,19}$/.test(expected)) throw new Error('bad-token')
      const parent = expected ?? '0'
      const fingerprint = digest(bytes)

      db.exec('BEGIN IMMEDIATE')
      try {
        const current = head.get(tenant, id)
        if ((current ? current.token : null) !== expected) {
          const previous = proof.get(tenant, id, parent)
          db.exec('ROLLBACK')
          if (!previous) return { status: 'uncertain' }
          if (previous.digest === fingerprint) return { status: 'replayed' }
          return { status: 'conflict' }
        }
        const next = BigInt(parent) + 1n
        if (next > 0xffff_ffff_ffff_ffffn) throw new Error('token-exhausted')
        const token = String(next)
        install.run(tenant, id, token, bytes)
        attest.run(tenant, id, parent, fingerprint)
        if (next > 2n) trim.run(tenant, id, String(next - 3n))
        db.exec('COMMIT')
        return { status: 'stored', token }
      } catch (error) {
        if (db.isTransaction) db.exec('ROLLBACK')
        throw error
      }
    },
  }
}
