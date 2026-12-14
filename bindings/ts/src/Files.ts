/** Private files owned by a single machine. @module */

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

/** Serializable observation, never a grant. A write anywhere on the volume invalidates it. */
export type File = {
  /** First byte after the range. */
  readonly endByte: number
  /** Only a read issues an observation. */
  readonly [observation]: true
  /** Absolute virtual path. */
  readonly path: string
  /** First observed byte. */
  readonly startByte: number
  /** Opaque machine and revision identity. */
  readonly version: string
} & ({ readonly whole: false } | { readonly whole: true })

/** Direct operations on /work. The owner serializes commits across all views. */
export type Files = {
  /** Append a suffix, creating a missing file under an existing directory. */
  appendFile(options: { data: Bytes; path: Bytes }): Promise<Committed<Uint8Array>>
  /** Apply a unified diff under a directory at one volume version, or change nothing. */
  applyPatch(options: {
    ifVersion: string
    patch: string
    path: string
  }): Promise<Commit | { status: 'invalid-patch' | 'no-match' }>
  /** Replace one exact match in the observed lines. Only a whole read permits replaceAll. */
  edit(
    options: {
      newText: string
      oldText: string
      path?: never
      /** Persist one reply per stream. Start at one and advance after consuming the reply. */
      request?: { sequence: number; stream: string }
    } & ({ file: File; replaceAll?: false } | { file: WholeFile; replaceAll: boolean }),
  ): Promise<Commit | { status: 'ambiguous' | 'no-match' }>
  /** Match a relative pattern against UTF-8 paths. Return absolute paths and any truncation. */
  glob(options: Scan & { pattern: string }): Promise<{
    paths: readonly string[]
    truncated: boolean
  }>
  /** Find nonoverlapping literal matches in UTF-8 files. */
  grep(options: Scan & { text: string }): Promise<{
    matches: readonly Match[]
    truncated: boolean
  }>
  /** Open a file for reading. Close each handle explicitly. */
  open(options: { path: Bytes }): Promise<Handle>
  /** Copy a byte range, stopping at EOF. Omit range for the entire file. */
  readFile(options: {
    path: Bytes
    range?: { length: number; offset: bigint }
  }): Promise<Uint8Array>
  /** Read complete UTF-8 lines, including their line endings. Line numbers start at one. */
  readText(options: { lineCount?: number; path: string; startLine?: number }): Promise<Text>
  /** Move a readable file between two writable paths. Open handles retain the original file. */
  rename(options: { path: Bytes; to: Bytes }): Promise<void>
  /** Remove a file name without closing its handles. */
  rm(options: { path: Bytes }): Promise<void>
  /** Create only if absent, or explicitly replace an existing file without a version check. */
  writeFile(options: {
    data: Bytes
    mode: 'create' | 'replace'
    path: Bytes
  }): Promise<Commit<Uint8Array>>
  /** Create a new file by path, or replace an observed whole file at its original version. */
  writeText(
    options: { text: string } & (
      | { file?: never; path: string }
      | { file: WholeFile; path?: never }
    ),
  ): Promise<Commit>
}

/** A read-only reference bound to the view that opened it. */
export type Handle = {
  /** Release this reference without closing its duplicates. */
  close(): Promise<void>
  /** Open another reference with the same cursor. */
  dup(): Promise<Handle>
  /** Copy up to length bytes. An explicit offset leaves the shared cursor unchanged. */
  read(options: { length: number; offset?: bigint }): Promise<Uint8Array>
  /**
   * Fill the supplied byte view and return the count, or zero at EOF. Leave its tail intact.
   * Omit offset to advance the shared cursor. The handle never retains the buffer.
   */
  readInto(options: { buffer: Uint8Array; offset?: bigint }): Promise<number>
}

/** One literal match in a private file. */
export type Match = {
  /** First byte after the match. */
  endByte: number
  /** Line containing the first byte, starting at one. */
  line: number
  /** Absolute virtual path. */
  path: string
  /** Offset from the beginning of the file in bytes. */
  startByte: number
}

/** An explicit policy grants only the listed absolute virtual roots. */
export type Permissions = {
  /** Read files at or under each path. */
  read?: readonly string[]
  /** Modify files at or under each path. Guarded operations require read access too. */
  write?: readonly string[]
}

/** A directory walk reports truncation when it reaches a limit. */
export type Scan = {
  /** Byte budget. @default 67108864 */
  maxBytes?: number
  /** Entry budget. @default 16384 */
  maxEntries?: number
  /** Result budget, at most 4096. @default 4096 */
  maxResults?: number
  /** Virtual directory to search. */
  path: string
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
