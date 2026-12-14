/** Shell requests and replies on a private machine. @module */
import type { Store } from './Recovery.js'

/** A portable shell job on a single mounted workspace. */
export type Advance = {
  /** Stable checkpoint key of one to 64 ASCII letters, digits, underscores or hyphens. */
  job: string
  /** Complete script, identical on each advance. */
  source: string
  /** Host-owned checkpoint store, separate from the mount journal. */
  store: Store
}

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
   * Commit one transition or return an existing terminal receipt. Undefined means more work.
   * Scope programs explicitly with fs, sh and the required utilities. Only a pending effect
   * claims the mount. Worker and store failures propagate. An uncertain commit rejects with
   * `Os.HostError('uncertain')`, a lost comparison with `Os.HostError('conflict')`.
   */
  advance(options: Advance): Promise<Result | undefined>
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
