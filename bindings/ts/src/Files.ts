/** Private files owned by a single sandbox. @module */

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
  /** Opaque sandbox and revision identity. */
  readonly version: string
} & ({ readonly whole: false } | { readonly whole: true })

/** Direct operations on /work. The owner serializes commits across all views. */
export type Files = {
  /** Append a suffix, creating a missing file under an existing directory. */
  appendFile(options: { data: Bytes; path: Bytes }): Promise<Committed<Uint8Array>>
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
  /** Copy a byte range, stopping at EOF. Omit range for the entire file. */
  readFile(options: {
    path: Bytes
    range?: { length: number; offset: bigint }
  }): Promise<Uint8Array>
  /** Read complete UTF-8 lines, including their line endings. Line numbers start at one. */
  readText(options: { lineCount?: number; path: string; startLine?: number }): Promise<Text>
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

/** An explicit policy grants only the listed absolute virtual roots. */
export type Permissions = {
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
