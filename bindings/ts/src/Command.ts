/** Host commands exchange bytes with the private job scheduler. @module */

/** One synchronous response to a poll. */
export type Action =
  | FileAction
  | { type: 'exit'; code: number }
  | { type: 'fail' | 'yield' }
  | { type: 'pipeline'; commands: readonly Invocation[] }
  | { type: 'read'; size: number }
  | { type: 'stderr' | 'stdout'; bytes: Uint8Array }

/** Only the owner registers handlers. Views may start jobs within their own grants. */
export type Commands = {
  /** Start and wait for one command. Admission errors reject with `Os.HostError`. */
  exec(options: Options): Promise<Result>
  /**
   * Admit a job or throw `Os.HostError`. The first wait starts dispatch.
   * Local Node packages load the scheduler synchronously on first use. An unavailable image
   * throws `unsupported`. An incompatible utility manifest throws `mismatch`.
   */
  spawn(options: Options): Job
}

/** The last operation's completion and this process's private state. */
export type Context = {
  /** Literal arguments without the program name. */
  readonly args: readonly string[]
  /** The pipe has no reader. */
  readonly broken: boolean
  /** Pipeline exit code. */
  readonly code: number
  /** Number of bytes the last operation transferred. */
  readonly count: number
  /** No input remains. */
  readonly eof: boolean
  /** First poll for this process. */
  readonly initial: boolean
  /** Bytes from the last read. */
  readonly input: Uint8Array
  /** Registered command name. */
  readonly name: string
  /** Completion of a scratch file request, absent for other actions. */
  readonly reply?: FileReply
  /** Mutable 65,536-byte slot. Changes persist at poll return. */
  readonly state: Uint8Array
}

/** Request one file in the job's private `/tmp`. No host paths participate. */
export type FileAction = {
  /** Bytes to write or append. @default Empty */
  data?: Uint8Array
  /** Strictly increasing unsigned 32-bit request identifier within this process. */
  id: number
  /** File operation. */
  kind: 'append' | 'read' | 'write'
  /** Absolute path of the form `/tmp/name` without subdirectories. */
  path: string
  /** Request a file operation. */
  type: 'file'
}

/** Successful reads return the file contents. Writes and appends return empty bytes. */
export type FileReply =
  | { type: 'denied' | 'missing' | 'uncertain' }
  | { type: 'ok'; bytes: Uint8Array }

/** A named process, alone or in a pipeline. */
export type Invocation = {
  /** Literal arguments. @default [] */
  args?: readonly string[]
  /** A command in this view, never a host path lookup. */
  name: string
}

/** Both operations converge on the same receipt. */
export type Job = {
  /** Stop the job and its descendants. */
  cancel(): Promise<Result>
  /** Wait for the job to finish. */
  wait(): Promise<Result>
}

/** Input ends after the supplied bytes. */
export type Options = Invocation & {
  /**
   * Permit one HTTPS exchange across this job and its descendants within ten seconds of spawn.
   * Supply 1 to 240 printable ASCII characters except double quotes and backslashes.
   * Never reuse an identity for a different job. The journal key is `[networkId, "net"]` as JSON.
   */
  networkId?: string
  /** Initial input. @default Empty */
  stdin?: Uint8Array
}

/** Only a normal exit carries a code. */
export type Result = {
  /** Fuel across all descendants. */
  readonly fuel: number
  /** Diagnostic bytes. */
  readonly stderr: Uint8Array
  /** Output bytes. */
  readonly stdout: Uint8Array
  /** Output exceeded the capture limit. */
  readonly truncated: boolean
} & (
  | { status: 'cancelled' | 'failed' | 'limited' | 'uncertain' }
  | { status: 'exited'; code: number }
)
