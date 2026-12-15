/** Private files owned by a single sandbox. @module */

/**
 * Host storage that replaces the private tree for `fs`, guest `sandbox.fs` and Node `fs`.
 * Paths are absolute and relative to the root (`/work` by default), so `/work/src/a` arrives
 * as `/src/a` and the root as `/`. Every call is synchronous. Throw an error whose `code` is
 * `ENOENT`, `EEXIST`, `ENOTDIR`, `EISDIR`, `ENOTEMPTY` or `EACCES`. Any other throw reports
 * `storage`.
 */
export type Backend = {
  /** List a directory. Order does not matter. */
  readonly list: (path: string) => readonly { name: string; type: 'directory' | 'file' }[]
  /** Create one directory. The parent exists. */
  readonly mkdir: (path: string) => void
  /** Return a file's bytes. */
  readonly read: (path: string) => Uint8Array
  /** Remove a file or an empty directory. */
  readonly remove: (path: string) => void
  /** Move a path, replacing a file or an empty directory at the target. */
  readonly rename: (path: string, target: string) => void
  /** Describe a path, or throw `ENOENT`. Directories report size zero. */
  readonly stat: (path: string) => { size: number; type: 'directory' | 'file' }
  /** Create or replace a file. The parent exists. */
  readonly write: (path: string, data: Uint8Array) => void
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
  /** Opaque sandbox and revision identity. */
  readonly version: string
} & ({ readonly whole: false } | { readonly whole: true })

/** Direct operations on /work. The owner serializes commits across all views. */
export type Files = {
  /** Check that a readable path exists. */
  access(path: string): Promise<void>
  /** Append a suffix, creating a missing file under an existing directory. */
  appendFile(path: Bytes, data: Bytes): Promise<Committed<Uint8Array>>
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
  /** Create a directory and optionally its missing parents. */
  mkdir(path: string, options?: { recursive?: boolean }): Promise<void>
  /** Create a unique directory and return its absolute path. */
  mkdtemp(prefix: string): Promise<string>
  /** List immediate children in byte order. */
  readdir<T extends boolean = false>(
    path: string,
    options?: { withFileTypes?: T },
  ): Promise<T extends true ? { name: string; type: 'file' | 'directory' }[] : string[]>
  /** Copy bytes up to EOF or decode the entire file as UTF-8. */
  readFile<
    T extends 'utf8' | { range?: { length: number; offset: bigint } } | undefined = undefined,
  >(
    path: Bytes,
    options?: T,
  ): Promise<T extends 'utf8' ? string : Uint8Array>
  /** Read complete UTF-8 lines, including their line endings. Line numbers start at one. */
  readText(path: string, options?: { lineCount?: number; startLine?: number }): Promise<Text>
  /** Resolve an existing virtual path. */
  realpath(path: string): Promise<string>
  /** Move an entry within the volume. */
  rename(path: string, dest: string): Promise<void>
  /** Remove a file or, with recursive, a tree. Force tolerates a missing path. */
  rm(path: string, options?: { force?: boolean; recursive?: boolean }): Promise<void>
  /** Inspect kind and byte size. */
  stat(path: string): Promise<{ size: number; type: 'file' | 'directory' }>
  /** Resize a file, filling new bytes with zeros. */
  truncate(path: string, length?: number): Promise<void>
  /** Remove a file, never a directory. */
  unlink(path: string): Promise<void>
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
