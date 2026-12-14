/** Proposed machine storage contract. Live providers retain their files. @module */

/** Storage fields of Os.create and Os.restore, with or without live mounts. */
export type StoredOptions = {
  /** Select one machine within this tenant. @default 'default' */
  id?: string
  /** Recover execution and private files. Only the host holds this capability. */
  store: Store
}

/** Only a fresh commit supplies the next token. Historical success grants no authority. */
export type Exchange =
  | { status: 'stored'; token: string }
  | { status: 'replayed' }
  | { status: 'conflict' }
  | { status: 'uncertain' }

/** One linearizable head per instance and immutable blocks within an authenticated tenant. */
export type Store = {
  /** Install the exact head once from expected. Null requires an absent instance. */
  compareExchange(options: {
    expected: string | null
    head: Uint8Array
    id: string
  }): Promise<Exchange>
  /** Return one consistent, owned pair. Only absence returns null. */
  load(id: string): Promise<{ head: Uint8Array; token: string } | null>
  /** Return verified bytes. Missing or damaged data rejects the read. */
  readBlock(options: { digest: string; id: string }): Promise<Uint8Array>
  /** Persist exact bytes under their SHA-256 digest. Identical puts are safe. */
  writeBlock(options: { data: Uint8Array; digest: string; id: string }): Promise<void>
}
