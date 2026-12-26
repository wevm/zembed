/**
 * Shell scripts on a runtime's private files.
 * @module
 */
import type { ScriptOptions, Scripts } from './Cell.js'

/** A finished script: its exit code and both streams. */
export type Result = {
  /** The exit code of the last command, or the argument of `exit`. */
  readonly exitCode: number
  /** Standard error, decoded as UTF-8. Invalid bytes become U+FFFD. */
  readonly stderr: string
  /** Standard output, decoded as UTF-8. Invalid bytes become U+FFFD. */
  readonly stdout: string
}

/** The `sh` namespace of a runtime or view. */
export type Shell = Scripts<Result, SpawnOptions> & {
  /**
   * Run a script to its end as `sh -c` runs it, with the view's file grants, fuel and
   * memory. A script calls a custom tool by its name, as `market.price ACME`, and fetches with
   * `curl`. A failed command, an unknown one, malformed source and a path outside the grants
   * end with bash's message and status. A view without `sh` rejects with `denied`, and running
   * out of fuel or memory rejects with `limit`.
   */
  exec(source: string): Promise<Result>
  /**
   * Report each command a script can run on the view, without running any, through the
   * parser that runs it. A host reads the report to run the whole script here or send it
   * elsewhere before it starts. `spawn` and `exec` give the same verdicts. A view without
   * `sh` rejects with `denied`, and `hostCommands` with `exec` rejects with `unsupported`.
   */
  inspect(source: string, options?: Inspect): Promise<Inspection>
}

/** Inputs for a manual shell run. */
export type SpawnOptions = ScriptOptions & {
  /**
   * Commands that go to the host as `sh.command`, though the runtime provides them, such as
   * `grep`. At most 64. A script still finds its own functions, a builtin such as `echo`, and
   * `sh` first.
   * @default []
   */
  hostCommands?: readonly string[]
}

/** How the inspected script runs. */
export type Inspect = {
  /**
   * Whether `exec` runs the script, where an `unknown` command ends with status 127. The
   * verdicts are the same either way.
   * @default false
   */
  readonly exec?: boolean
  /**
   * The commands `spawn` leaves to the host through its own `hostCommands`, which report as
   * `unknown`. `exec` takes none.
   * @default []
   */
  readonly hostCommands?: readonly string[]
}

/**
 * What runs a command: a builtin, a function of the script, a utility the shell provides,
 * which includes Python on a view that grants it, a registered tool, the host (`unknown`,
 * which `spawn` sends as `sh.command` and `exec` ends with status 127), or only a run
 * (`dynamic`). `redirection` is a command of redirections and assignments alone.
 */
export type Kind =
  | 'builtin'
  | 'dynamic'
  | 'function'
  | 'redirection'
  | 'tool'
  | 'unknown'
  | 'utility'

/** Why a command is `dynamic`. */
export type Reason =
  | 'alias'
  | 'directory'
  | 'eval'
  | 'expansion'
  | 'files'
  | 'function'
  | 'nested'
  | 'path'
  | 'posix'
  | 'script'
  | 'search'
  | 'syntax'

/** One command a script can run, in source order. */
export type Command = {
  /** The arguments after quote removal, or null when any word expands. */
  readonly argv: readonly string[] | null
  /** What runs the command. */
  readonly kind: Kind
  /** The line the command starts on. */
  readonly line: number
  /** The command name, or null when it comes from an expansion. */
  readonly name: string | null
  /** Whether the utility takes its arguments, or null when no utility checks them. */
  readonly options: boolean | null
  /** Each file a redirection opens, with the grants' verdict, or null when it expands. */
  readonly paths: readonly {
    readonly access: 'read' | 'write'
    readonly allowed: boolean | null
    readonly path: string
  }[]
  /** Why the command is `dynamic`, or null. */
  readonly reason: Reason | null
  /** Each URL among the static arguments, with the network grant's verdict. */
  readonly urls: readonly { readonly allowed: boolean; readonly url: string }[]
}

/** What `inspect` reports of a script. */
export type Inspection = {
  /** The commands the script can run, in source order. */
  readonly commands: readonly Command[]
  /** False when a syntax error ends the script before its end. */
  readonly complete: boolean
  /**
   * Whether the whole script can run here: it parses, no command is dynamic or unknown,
   * every utility takes its arguments, and the grants allow every path and URL.
   */
  readonly runnable: boolean
  /** Where parsing stops, with the token bash names, or null. */
  readonly syntax: { readonly line: number; readonly token: string } | null
}
