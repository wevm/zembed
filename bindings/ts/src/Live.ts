/**
 * A live mount: one outside worker owns the files below a mount point, their revisions and the
 * effect journal. A claim fences every older session with a new epoch, and each effect carries
 * a caller-stable ID, so a retry after a lost reply returns the saved reply.
 * @module
 */
import * as Abi from './internal/Abi.js'
import * as Core from './internal/Core.js'

/** A workspace's authenticated identity. A new revision alone never changes it. */
export type Binding = {
  /** The workspace's lifetime. */
  readonly incarnation: string
  /** The provider's identity. */
  readonly provider: string
  /** The tenant's identity. */
  readonly tenant: string
  /** The workspace's identity within the tenant. */
  readonly workspace: string
}

/** The authority a claim asks for: the view's rights on the mount point and the byte cap. */
export type Grants = {
  /** The largest request body and reply, in bytes. */
  readonly maxBytes: number
  /** Whether the view reads the mount. */
  readonly read: boolean
  /** Whether the view writes the mount. */
  readonly write: boolean
}

/** One effect. Reuse an ID only for the exact same request on the original binding. */
export type Request = {
  /** The bytes to append or to replace with. Empty for a read. */
  readonly bytes: Uint8Array
  /** Stable across process restarts. */
  readonly id: string
  /** Absolute and below the mount point. The worker receives it below the mount point. */
  readonly path: string
} & (
  | {
      /** Reads and appends take no revision. */
      readonly expectedRevision?: undefined
      /** Read the file or append a suffix. */
      readonly op: 'append' | 'read'
    }
  | {
      /** The positive revision of the last observation. */
      readonly expectedRevision: number
      /** Replace the file only at the expected revision. */
      readonly op: 'replace'
    }
)

/** The file after the effect, at the effect's original position. */
export type Reply = {
  /** The file's bytes. */
  readonly bytes: Uint8Array
  /** The file's positive revision. */
  readonly revision: number
}

/**
 * The host's adapter to the authoritative journal. Each method may return a promise. Throw a
 * `Sandbox.HostError`, or any error whose `code` is `conflict`, `denied`, `fenced`, `invalid`,
 * `limit`, `not-found`, `uncertain` or `unsupported`, and the caller receives that code. Any
 * other throw reports `unavailable`.
 */
export type Worker = {
  /** The identity on the current connection. Without it, the core skips the identity check. */
  binding?: (() => Binding | Promise<Binding>) | undefined
  /**
   * Verify the binding and grants, fence every older epoch and return a positive epoch.
   * Without it, the core issues epochs and fences older sessions of this sandbox itself. The
   * expected binding is `undefined` for a mount without one.
   */
  claim?: ((expected: Binding | undefined, grants: Grants) => number | Promise<number>) | undefined
  /** Check the epoch, binding and grants within the effect's transaction. */
  execute(epoch: number, request: Request): Reply | Promise<Reply>
}

/** A live mount's options, as `live()` from `zembed/backends` takes them. */
export type Options = {
  /**
   * The identity the worker must report, compared before and after every call. Without it, the
   * core skips the identity check.
   */
  readonly binding?: Binding | undefined
  /** The largest request body and reply, positive and at most 16 MiB. */
  readonly maxBytes: number
  /** The adapter to the journal. */
  readonly worker: Worker
}

/** One claim of a live mount. A later claim fences it, and closing its view ends it. */
export type Session = {
  /** Run each effect in order. After an interruption, run the same list with the same IDs. */
  bulk(requests: readonly Request[]): Promise<readonly Reply[]>
  /** Release the claim's handle. A later call throws `closed`. */
  close(): void
  /** Run one effect, or return the saved reply of an effect the worker already ran. */
  execute(request: Request): Promise<Reply>
}

/** The journal entry under an effect's ID, as the worker reads it. */
export type Record = 'intent' | 'saved' | 'vacant'

/** What a worker does with one request. */
export type Action =
  | 'commit'
  | 'conflict'
  | 'fenced'
  | 'reject-binding'
  | 'replay'
  | 'retry'
  | 'uncertain'

/**
 * The decision a worker applies within its transaction, as the sandbox core computes it. An
 * exact request matches the journal entry in full: path, operation, bytes and revision. Each
 * call loads the core module, so pass `module` to reuse a compiled one.
 * @example
 * ```ts
 * import { Live } from 'zembed'
 *
 * const action = await Live.decide({
 *   append: true, binding: true, epoch: true, exact: false, record: 'vacant', revision: false,
 * })
 * console.log(action) // 'retry'
 * ```
 */
export async function decide(options: decide.Options): Promise<Action> {
  const { append, binding, epoch, exact, module, record, revision } = options
  const entry = Abi.liveRecords.findIndex((name) => name.toLowerCase() === record)
  if (entry < 0) throw new TypeError('record')
  const compiled =
    module ?? (await Core.compile({ intl: false, lib: 0, python: false, shell: false }))
  const core = await Core.instantiate(compiled, {})
  const flags =
    Number(binding) |
    (Number(epoch) << 1) |
    (Number(exact) << 2) |
    (Number(revision) << 3) |
    (Number(append) << 4)
  const action = Abi.liveActions[core.exports.zembed_live_decide(flags, entry)]!
  return action.replace(/[A-Z]/g, (c, at: number) => (at ? '-' : '') + c.toLowerCase()) as Action
}

/** Options of `decide`. */
export declare namespace decide {
  /** One observation of a worker's journal and file. */
  type Options = {
    /** Whether the request appends. */
    readonly append: boolean
    /** Whether the transaction's binding matches. */
    readonly binding: boolean
    /** Whether the request's epoch is the current one. */
    readonly epoch: boolean
    /** Whether the request matches the journal entry in full. */
    readonly exact: boolean
    /** A compiled sandbox core module to reuse. */
    readonly module?: WebAssembly.Module | undefined
    /** The journal entry under the request's ID. */
    readonly record: Record
    /** Whether the expected or observed revision is current. */
    readonly revision: boolean
  }
}
