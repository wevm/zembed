/** Review private file changes before publication to the original owner. @module */
import type { View } from './Os.js'

/** A private copy of the owner's files and grants, without tools or interpreters. */
export type Branch = View<'fs'> & {
  /** Close the branch when an `await using` declaration leaves scope. */
  [Symbol.asyncDispose](): Promise<void>
  /** Invalidate branch views. Existing reviews remain valid. */
  close(): Promise<void>
  /** Capture changes since the fork. Reject records above 16 MiB with `limit`. */
  diff(): Promise<Changes>
}

declare const review: unique symbol

/** Pass this exact value to the parent. Copies and edits cannot authorize other changes. */
export type Changes = {
  /** Review copies. Changing their bytes does not change what the parent publishes. */
  readonly entries: readonly Entry[]
  /** Only a branch can issue a review. */
  readonly [review]: true
}

/** One change to a private file. An absent file differs from an empty file. */
export type Entry = {
  /** Contents at review time, or null for a deletion. */
  readonly after: Uint8Array | null
  /** Contents at fork time, or null for a creation. */
  readonly before: Uint8Array | null
  /** Absolute virtual path in bytes. */
  readonly path: Uint8Array
}

/** Only a filesystem owner may fork or publish. */
export type Owner = {
  /** Publish atomically. A foreign review or changed base returns a conflict. */
  apply(options: {
    /** The original review remains valid across restores of the same stored machine. */
    changes: Changes
    /** Stored owners can replay the last reply per stream. Start at one, as for edit. */
    request?: { sequence: number; stream: string }
  }): Promise<{ status: 'committed' | 'conflict' }>
  /** Pin the published volume and open a volatile branch under the same file grants. */
  fork(): Promise<Branch>
}
