/**
 * Shell scripts on a sandbox's private files.
 * @module
 */
import type { Scripts } from './Cell.js'

/** A finished script: its exit code and both streams. */
export type Result = {
  /** The exit code of the last command, or the argument of `exit`. */
  readonly exitCode: number
  /** Standard error, decoded as UTF-8. Invalid bytes become U+FFFD. */
  readonly stderr: string
  /** Standard output, decoded as UTF-8. Invalid bytes become U+FFFD. */
  readonly stdout: string
}

/** The `sh` namespace of a sandbox or view. */
export type Shell = Scripts<Result> & {
  /**
   * Run a script to its end as `sh -c` runs it, with the view's file grants, fuel and
   * memory. A failed command, an unknown one, malformed source and a path outside the grants
   * end with bash's message and status, and no command ever reaches the host. A view without
   * `sh` rejects with `denied`, and running out of fuel or memory rejects with `limit`.
   */
  exec(source: string): Promise<Result>
}
