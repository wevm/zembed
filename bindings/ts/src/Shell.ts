/**
 * Shell scripts on a sandbox's private files.
 * @module
 */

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
export type Shell = {
  /**
   * Run a script to its end with the view's file grants, fuel and memory. A missing or
   * unsupported command and a literal path outside the grants reject with
   * `Sandbox.HostError` before the first command runs, and no command ever reaches the
   * host. Malformed source rejects with `syntax`. A failed file operation ends the script
   * with its error.
   */
  exec(source: string): Promise<Result>
}
