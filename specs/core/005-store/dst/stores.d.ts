/** Prototype factories for the SQLite experiments only. @module */
import type * as Sandbox from './Sandbox.js'

/** Open a dedicated IndexedDB database. Close the connection after the last owner stops. */
export function indexedDb(options: indexedDb.Options): Promise<indexedDb.Store>

/** Browser storage types without a dependency on DOM declarations. */
export declare namespace indexedDb {
  /** One database in the current origin and storage partition. */
  type Options = {
    /** Stable database name for one tenant. */
    name: string
  }
  /** Only the factory caller can release the underlying connection. */
  type Store = Sandbox.Store & {
    /** Stop accepting operations without deleting any data. */
    close(): void
  }
}

/** Keep machines across owner changes only while this store instance survives. */
export function memory(): Sandbox.Store

/** Borrow a local, synchronous SQLite connection. The caller closes it. */
export function sqlite(database: sqlite.Database, options?: sqlite.Options): Sandbox.Store

/** The SQLite adapter accepts a structural host connection, such as Node's DatabaseSync. */
export declare namespace sqlite {
  /** The adapter binds IDs, tokens and digests as text and content as bytes. */
  type Database = {
    /** Execute SQL without parameters. */
    exec(sql: string): void
    /** Report whether a rollback can still undo this transaction. */
    readonly isTransaction: boolean
    /** Prepare a parameterized read or write. */
    prepare(sql: string): {
      /** Read one row, or undefined for absence. */
      get(...values: readonly (string | Uint8Array)[]): Record<string, unknown> | undefined
      /** Report how many rows the statement changed. */
      run(...values: readonly (string | Uint8Array)[]): { changes: number | bigint }
    }
  }
  /** The host binds one tenant before passing the store to Sandbox. */
  type Options = {
    /** Supply a nonempty authenticated tenant on shared databases. Omit for a dedicated file. */
    tenant?: string
  }
}
