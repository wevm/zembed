/** Access a worker-owned volume at /w, independent of private files. @module */

/** Stable authenticated identity. A new revision alone does not change the binding. */
export type Binding = {
  /** Unique lifetime of this workspace. */
  readonly incarnation: string
  /** Provider identity. */
  readonly provider: string
  /** Tenant identity. */
  readonly tenant: string
  /** Workspace identity within the tenant. */
  readonly workspace: string
}

/** Replace all grants together. */
export type Grants = {
  /** Permit directory listings with read access. @default false */
  readonly list?: boolean
  /** Maximum request and reply bytes per file, at most 16 MiB. */
  readonly maxBytes: number
  /** Permit delivery of file contents. @default false */
  readonly read?: boolean
  /** Permit removal with read and write access. @default false */
  readonly remove?: boolean
  /** Permit mutations with read access. @default false */
  readonly write?: boolean
}

/** Explicit host registration. Installation alone claims nothing. */
export type Options = {
  /** Expected binding, independent of the current adapter. */
  readonly binding: Binding
  /** Authority for this mount alone. */
  readonly grants: Grants
  /** Host adapter to the authoritative journal. */
  readonly worker: Worker
}

/** Exact result at the effect's original position. */
export type Reply = {
  /** File contents, empty for removal, or sorted unique visible direct UTF-8 names with LF each. */
  readonly bytes: Uint8Array
  /** Positive u32 revision. */
  readonly revision: number
}

/** Reuse an id only for the exact same request on the original binding. */
export type Request = {
  /** Empty for reads, listings and removals. */
  readonly bytes: Uint8Array
  /** Stable per-effect identity across process restarts. */
  readonly id: string
  /** Absolute canonical path below /w. Listings also accept /w itself. */
  readonly path: string
} & (
  | {
      /** Only replacements and removals take a revision. */
      readonly expectedRevision?: never
      /** Create requires an absent file. Listings must fit both maxBytes and 65536 bytes. */
      readonly op: 'append' | 'create' | 'list' | 'read'
    }
  | {
      /** Positive revision from the last observation. */
      readonly expectedRevision: number
      /** Remove or replace only at the observed revision. */
      readonly op: 'remove' | 'replace'
    }
)

/** Live operations on the worker, never on the private volume. */
export type Session = {
  /** Run in order. After interruption, submit the same list with the same per-file ids. */
  bulk(requests: readonly Request[]): Promise<readonly Reply[]>
  /** Return the original receipt or throw a MountError, including uncertain for a bare intent. */
  execute(request: Request): Promise<Reply>
}

/** The worker owns authorization, fencing and durable reconciliation, not the SDK. */
export type Worker = {
  /** Return the authenticated identity on the current connection. */
  binding(): Binding | Promise<Binding>
  /** Atomically verify binding and rights, fence prior owners and return a positive u32. */
  claim(expected: Binding, grants: Grants): number | Promise<number>
  /**
   * Check epoch, binding and grants atomically with each effect and receipt lookup.
   * Reject id reuse with different input. Never dispatch an intent without a receipt again.
   */
  execute(epoch: number, request: Request): Reply | Promise<Reply>
  /** Opt in to atomic create only if absent. Otherwise the host rejects create as unsupported. */
  readonly supportsCreate?: boolean
}

/** Admission or journal failure. Never infer a safe retry from a transport failure. */
export class MountError extends Error {
  /** Machine-readable rejection. */
  readonly code:
    | 'closed'
    | 'conflict'
    | 'denied'
    | 'fenced'
    | 'invalid'
    | 'limit'
    | 'not-found'
    | 'unavailable'
    | 'uncertain'
    | 'unsupported'
  /** Error class identifier. */
  override readonly name = 'Mount.MountError'

  constructor(code: MountError['code']) {
    super(code)
    this.code = code
  }
}
