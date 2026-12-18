/**
 * Python on a sandbox's private files.
 * @module
 */
import type { Script, ScriptOptions, Scripts } from './Cell.js'

/** A finished run: its exit code and both streams. */
export type Result = {
  /** 0 at the end of the source, 1 after an uncaught exception, or the code of `sys.exit`. */
  readonly exitCode: number
  /** Standard error, decoded as UTF-8. An uncaught exception prints its traceback here. */
  readonly stderr: string
  /** Standard output, decoded as UTF-8. */
  readonly stdout: string
}

/** Options for one run. */
export type Options = {
  /** `sys.argv` after `-c`, at most 15 entries. */
  readonly argv?: readonly string[] | undefined
  /** The text `sys.stdin` and `input()` read. */
  readonly stdin?: string | undefined
}

/** The `py` namespace of a sandbox or view. */
export type Python = Scripts<Result> & {
  /**
   * Run a source to its end as `python -c` runs it, with the view's file grants, fuel and
   * memory. `open` and `os` reach only the view's files, and a path outside them raises
   * `PermissionError`. A view without `py` rejects with `denied`, and running out of fuel or
   * memory rejects with `limit`.
   */
  exec(source: string, options?: Options): Promise<Result>
  /**
   * Run until a tool or a host module needs a reply. Before any guest code runs, a source
   * whose imports name a module the machine lacks, such as `numpy`, yields the whole script as
   * `py.command` with `{ source, argv, stdin, cwd, modules }`. The reply
   * `{ status, stdout?, stderr? }` becomes the result. A rejection runs the source in the
   * cell, which then raises `ModuleNotFoundError`.
   */
  spawn(source: string, options?: ScriptOptions): Script<Result>
}
