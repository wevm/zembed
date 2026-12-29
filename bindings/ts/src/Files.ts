/** Private files owned by a single runtime. @module */
import type * as Live from './Live.js'

/**
 * Host storage that replaces the private tree for `fs`, guest `tools.fs` and Node `fs`, or
 * serves one mount beside it. Paths are absolute and relative to the root (`/work` by default)
 * or the mount point, so `/work/src/a` arrives as `/src/a` and the root as `/`. Every call is
 * synchronous, or returns a promise that a guest's asynchronous file calls and the host's file
 * calls wait on. A synchronous Node call on a path whose answer has not landed stops the cell
 * at the call on an `fs.load` wait, which `exec` and `next()` settle once the answer lands. Throw an error whose `code` is `ENOENT`, `EEXIST`, `ENOTDIR`,
 * `EISDIR`, `ENOTEMPTY`, `EACCES`, `EXDEV` or `EBUSY`, and a guest reads the same code. Throw
 * `EINVAL` for a name the host cannot store, which reports `invalid-path`. Any other throw
 * reports `storage`. `stat` may report a symbolic link, whose `read` returns its target, and
 * the entry's `mode` and `mtimeMs`. Missing fields default to mode `0o644` for a file, `0o755`
 * for a directory and `0o777` for a link, and to the runtime's clock. A writable backend
 * keeps no metadata changes, so `chmod`, `chown`, `utimes`, `symlink` and `link` throw
 * `unsupported`. A read-only backend's overlay keeps modes, times and links itself.
 */
export type Backend = {
  /** List a directory. Order does not matter. */
  readonly list: (path: string) => Answer<readonly Entry[]>
  /**
   * A live mount, as `live()` from `zembed/backends` returns. Guest calls never reach it, and
   * the runtime calls none of the other methods. Only `claim` reaches its worker.
   */
  readonly live?: Live.Options | undefined
  /** Create one directory. The parent exists. */
  readonly mkdir?: ((path: string, change: Backend.Change) => Answer<void>) | undefined
  /** Return a file's bytes. */
  readonly read: (path: string) => Answer<Uint8Array>
  /** Remove a file or an empty directory. */
  readonly remove?: ((path: string, change: Backend.Change) => Answer<void>) | undefined
  /**
   * A GitHub repository the runtime serves itself, as `github()` from `zembed/backends`
   * returns. The runtime then calls none of the other methods and fetches through `fetch`.
   */
  readonly repository?: Repository | undefined
  /** Move a path, replacing a file or an empty directory at the target. */
  readonly rename?:
    | ((path: string, target: string, change: Backend.Change) => Answer<void>)
    | undefined
  /** Describe a path, or throw `ENOENT`. Directories report size zero. */
  readonly stat: (path: string) => Answer<Stat>
  /** The revision the backend serves, such as a commit. `changes` reports it. */
  readonly version?: string | undefined
  /**
   * Create or replace a file. The parent exists. A backend without `write` is read-only: the
   * runtime keeps every edit in its private tree and never calls `mkdir`, `remove` or
   * `rename`. `changes` reads the edits back and `apply` sets them.
   */
  readonly write?:
    | ((path: string, data: Uint8Array, change: Backend.Change) => Answer<void>)
    | undefined
}

/** The types of `Backend`. */
export declare namespace Backend {
  /** What each change carries beside its paths and bytes. */
  type Change = {
    /**
     * The operation ID of the guest call that makes the change: `turn-7/2` for a `tools.fs`
     * call, or the cell's scope, `#` and the change's number for a Node file call, such as
     * `turn-7#3`. A replay, a restore and a takeover send a change again under the same ID, and
     * one call changes each path once. Key a receipt on the ID and the path to apply each
     * change once. Empty outside a journaled call, such as a host's own `runtime.fs` call.
     */
    operationId: string
  }
}

/**
 * A read-only mount's edits. Paths are absolute below the mount. Apply them in this order: the
 * deletions outside every move's target, then the moves, then the other deletions, then
 * directories, modes, files and links.
 */
export type Changes = {
  /** Each path removed from the backend's view, with everything below it. */
  deleted: readonly string[]
  /** Each directory made that the backend lacks. */
  directories: readonly string[]
  /** Each file written, with its bytes. */
  files: Readonly<Record<string, Uint8Array>>
  /** Each symbolic link made, with its target. */
  links?: Readonly<Record<string, string>>
  /**
   * Each permission change: a written file's bits other than `0o644`, and a directory's that
   * differ from the backend's, or from `0o755` for a directory made.
   */
  modes?: Readonly<Record<string, number>>
  /** Each directory a rename moved, by its new path, with the backend's path it shows. */
  moved?: Readonly<Record<string, string>>
  /** The backend's `version` when the edits were read. */
  version?: string
}

/** The outcome of `apply`. */
export type Applied = {
  /**
   * The paths that changed, or the paths both sides changed differently, sorted. A conflict over
   * the backend's revision lists none.
   */
  paths: readonly string[]
  /** `committed` when every change landed, `conflict` when nothing changed. */
  status: 'committed' | 'conflict'
  /** The backend's revision. */
  version?: string
}

/** A GitHub repository at one ref, read-only. */
export type Repository = {
  /** Fetches each request. Defaults to `globalThis.fetch`. */
  readonly fetch?: typeof globalThis.fetch | undefined
  /**
   * The newest commits a read-only `.git` serves to `git`, at most 1000. `Runtime.create`
   * lists them with one request per 100, and older trees and files load on first use. Creation
   * rejects with `storage` for a repository whose file list GitHub truncates.
   * @default 0
   */
  readonly history?: number | undefined
  /** The account or organization. */
  readonly owner: string
  /** Globs relative to the repository root whose files load during `Runtime.create`. */
  readonly preload?: readonly string[] | undefined
  /** A branch, tag or commit. Defaults to `HEAD`. The runtime pins its commit once. */
  readonly ref?: string | undefined
  /** The repository's name. */
  readonly repo: string
  /** A token sent as `Authorization: Bearer`. */
  readonly token?: string | undefined
}

/** A backend's answer, now or later. */
export type Answer<value> = value | Promise<value>

/** One directory entry of a backend. */
export type Entry = { name: string; type: 'directory' | 'file' | 'symlink' }

/** A backend's description of one path. A link's size counts its target's bytes. */
export type Stat = {
  /** The permission bits, such as `0o755`. */
  mode?: number | undefined
  /** The modification time in milliseconds since the Unix epoch. */
  mtimeMs?: number | undefined
  size: number
  type: 'directory' | 'file' | 'symlink'
}

/** A string encodes as UTF-8. Byte operations preserve arbitrary bytes. */
export type Bytes = string | Uint8Array

/** Byte writes return absolute byte paths. Text writes return absolute strings. */
export type Committed<path extends Bytes = string> = {
  /** Every path changed in the same transition. */
  paths: readonly path[]
  /** The volume published all changes. */
  status: 'committed'
  /** Version immediately after the write. */
  version: string
}

/** One successful volume transition or a refusal without mutation. */
export type Commit<path extends Bytes = string> = Committed<path> | { status: 'conflict' }

declare const observation: unique symbol

/** Serializable observation, never a grant. Changing or replacing this file invalidates it. */
export type File = {
  /** First byte after the range. */
  readonly endByte: number
  /** Only a read issues an observation. */
  readonly [observation]: true
  /** Absolute virtual path. */
  readonly path: string
  /** First observed byte. */
  readonly startByte: number
  /** Opaque runtime and revision identity. */
  readonly version: string
} & ({ readonly whole: false } | { readonly whole: true })

/**
 * Direct operations on /work. The owner serializes commits across all views. Paths follow
 * symbolic links, at most 40 of them, and a longer chain throws `loop`. Both a link and its
 * target must pass the grants, and a target outside the volume throws `denied`.
 */
export type Files = {
  /** Check that a readable path exists. */
  access(path: string): Promise<void>
  /**
   * Apply a Hand's `changes` to the read-only mount at `mount` against the `base` record it
   * started from, all or none. A path the Hand left as `base` showed it keeps this runtime's
   * newer edit, and a path `base` named that `changes` omits returns to the backend's view. A
   * path both sides changed differently, or a backend revision that differs from either
   * record's, returns `conflict` and changes nothing. A store commits every change at once.
   */
  apply(
    mount: string,
    changes: Partial<Changes>,
    options: { base: Partial<Changes> },
  ): Promise<Applied>
  /** Read back the edits to the read-only mount at `mount`. */
  changes(mount: string): Promise<Changes>
  /**
   * Claim the live mount at `mount` for this view, which fences every earlier claim. The
   * view's grants on the mount point bound the claim. Throws `not-found` for a path that names
   * no live mount and `denied` for a view that cannot read it.
   */
  claim(mount: string): Promise<Live.Session>
  /** Append a suffix, creating a missing file under an existing directory. */
  appendFile(path: Bytes, data: Bytes): Promise<Committed<Uint8Array>>
  /** Replace the permission bits, such as `0o755`, and keep the type bits. */
  chmod(path: string, mode: number): Promise<void>
  /** Store the owner and group. The volume enforces no ownership. */
  chown(path: string, uid: number, gid: number): Promise<void>
  /** Copy one file. Set exclusive to refuse replacement. */
  copyFile(path: string, dest: string, options?: { exclusive?: boolean }): Promise<void>
  /** Copy a file or, with recursive, a directory tree. */
  cp(path: string, dest: string, options?: { recursive?: boolean; force?: boolean }): Promise<void>
  /** Replace one exact match in the observed lines. Only a whole read permits replaceAll. */
  edit<F extends File>(
    file: F,
    options: {
      newText: string
      oldText: string
      path?: never
      /** Persist one reply per stream. Start at one and advance after consuming the reply. */
      request?: { sequence: number; stream: string }
      replaceAll?: [F] extends [WholeFile] ? boolean : false
    },
  ): Promise<Commit | { status: 'ambiguous' | 'no-match' }>
  /** List matching paths within the view. */
  glob(pattern: string): Promise<string[]>
  /** Add the name `dest` for the file at `path`. Both names share bytes and metadata. */
  link(path: string, dest: string): Promise<void>
  /** Describe a final symbolic link itself instead of its target. */
  lstat(path: string): Promise<Stats>
  /** Set the times of a symbolic link itself, or of any other entry, as `utimes` takes them. */
  lutimes(path: string, atime: number | Date, mtime: number | Date): Promise<void>
  /** Create a directory and optionally its missing parents. */
  mkdir(path: string, options?: { recursive?: boolean }): Promise<void>
  /** Create a unique directory and return its absolute path. */
  mkdtemp(prefix: string): Promise<string>
  /** List immediate children in byte order. */
  readdir<T extends boolean = false>(
    path: string,
    options?: { withFileTypes?: T },
  ): Promise<T extends true ? { name: string; type: 'directory' | 'file' | 'symlink' }[] : string[]>
  /** Copy bytes up to EOF or decode the entire file as UTF-8. */
  readFile<
    T extends 'utf8' | { range?: { length: number; offset: bigint } } | undefined = undefined,
  >(
    path: Bytes,
    options?: T,
  ): Promise<T extends 'utf8' ? string : Uint8Array>
  /** Return the target a symbolic link stores. */
  readlink(path: string): Promise<string>
  /** Read complete UTF-8 lines, including their line endings. Line numbers start at one. */
  readText(path: string, options?: { lineCount?: number; startLine?: number }): Promise<Text>
  /** Resolve an existing virtual path. */
  realpath(path: string): Promise<string>
  /** Move an entry within the volume. */
  rename(path: string, dest: string): Promise<void>
  /** Remove a file or, with recursive, a tree. Force tolerates a missing path. */
  rm(path: string, options?: { force?: boolean; recursive?: boolean }): Promise<void>
  /** Remove an empty directory or, with recursive, a directory tree, never a file. */
  rmdir(path: string, options?: { recursive?: boolean }): Promise<void>
  /** Inspect an entry, following every symbolic link. */
  stat(path: string): Promise<Stats>
  /** Create a symbolic link at `path` that points to `target`, as Node's argument order has it. */
  symlink(target: string, path: string): Promise<void>
  /** Resize a file, filling new bytes with zeros. */
  truncate(path: string, length?: number): Promise<void>
  /** Remove a file, never a directory. */
  unlink(path: string): Promise<void>
  /** Set access and modification times, as seconds since the Unix epoch or as dates. */
  utimes(path: string, atime: number | Date, mtime: number | Date): Promise<void>
  /** Create or overwrite. An explicit mode requires absence or presence respectively. */
  writeFile(
    path: Bytes,
    data: Bytes,
    options?: { mode: 'create' | 'replace' },
  ): Promise<Commit<Uint8Array>>
  /** Create a new file by path, or replace an observed whole file at its original version. */
  writeText(path: string | WholeFile, text: string): Promise<Commit>
}

/** Naming `read` or `write` replaces both file lists. Omitted `env` and `net` inherit. */
export type Permissions = {
  /** Keep only these environment variable names. */
  env?: readonly string[]
  /** Exact hostnames that guest `fetch` may reach over HTTPS. @default [] */
  net?: readonly string[]
  /** Read files at or under each path. */
  read?: readonly string[]
  /** Modify files at or under each path. Guarded operations require read access too. */
  write?: readonly string[]
}

/**
 * Node's `Stats` fields as plain data. Writes stamp the runtime's clock, or the host's without
 * one. Reads leave `atimeMs` unchanged.
 */
export type Stats = {
  /** Last access in milliseconds since the Unix epoch. */
  atimeMs: number
  /** Creation in milliseconds since the Unix epoch. */
  birthtimeMs: number
  /** Last change of bytes or metadata in milliseconds since the Unix epoch. */
  ctimeMs: number
  /** Group id. @default 0 */
  gid: number
  /** Type and permission bits, such as `0o100644` for a new file. */
  mode: number
  /** Last change of bytes in milliseconds since the Unix epoch. */
  mtimeMs: number
  /** Names of a file, or 2 plus the subdirectories of a directory. */
  nlink: number
  /** Bytes of a file, or of a link's target. Directories report 0. */
  size: number
  /** Kind of entry. Only `lstat` reports `symlink`. */
  type: 'directory' | 'file' | 'symlink'
  /** User id. @default 0 */
  uid: number
}

/** A line window. A partial request can succeed without truncation. */
export type Text = {
  /** Pass to a guarded mutation, including across a change of directory. */
  file: File
  /** Number of returned lines. */
  lineCount: number
  /** Requested first line. */
  startLine: number
  /** Exact text, including a possible BOM. */
  text: string
  /** True only if a resource limit shortened the requested window. */
  truncated: boolean
}

/** Observation that covers every byte of the file. */
export type WholeFile = Extract<File, { whole: true }>
