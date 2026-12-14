/** Shell requests and replies on a private machine. @module */

/** Static command discovery under the current grants. */
export type Inspection = {
  /** Literal names in parser order, including repeats. */
  readonly commands: readonly string[]
  /** Distinct unregistered names in first-use order. */
  readonly missing: readonly string[]
  /** Obstacles to execution with their byte offsets in the UTF-8 source. */
  readonly reasons: readonly Reason[]
  /** Static support grants no permission to execute. */
  readonly supported: boolean
}

/** One obstacle in the inspected script. */
export type Reason = {
  /** Diagnostic identifier. */
  readonly code: string
  /** Byte position in the source. */
  readonly offset: number
}

/** Terminal shell status with independent copies of both byte streams. */
export type Result = {
  /** Guest exit status. */
  readonly exitCode: number
  /** Standard error bytes. */
  readonly stderr: Uint8Array
  /** Standard output bytes. */
  readonly stdout: Uint8Array
}

/** Operations reject invalid source, denied requests and exhausted limits with `Os.HostError`. */
export type Shell = {
  /**
   * Execute the original source without a host shell. The first live operation claims `/w`
   * for this script under the current fs and mount grants. Worker errors propagate without retry.
   * With `sh` and `py` grants, standalone `python` and `python3` commands use `py.command`.
   * The shell rejects pipelines and redirections on Python commands before execution.
   */
  exec(options: { source: string }): Promise<Result>
  /** Inspect the entire script without executing commands or opening files. */
  inspect(options: { source: string }): Promise<Inspection>
}
