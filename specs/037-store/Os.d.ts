/** Proposed host contract for private durable machines. No SDK exports yet. @module */

/** Top-level options for both Os.create and Os.restore on a durable private machine. */
export type DurableOptions = {
  /** Stable across claims, jobs and restarts. Never a host path or credential. */
  id: string
  /** Host capability. Never pass it to a scoped view, guest or program. */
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
