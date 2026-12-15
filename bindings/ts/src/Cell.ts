/**
 * Describes JavaScript cells, their effects and persistent sessions.
 * @module
 */

/** Values that cross the cell boundary as JSON. */
export type Json =
  | boolean
  | null
  | number
  | string
  | readonly Json[]
  | { readonly [key: string]: Json }

/** A host request. IDs belong to one cell. */
export type Call =
  | {
      /** Whole milliseconds until the callback runs. */
      delayMs: number
      /** Call to settle with null. */
      id: number
      /** Timer request. */
      type: 'timer'
    }
  | {
      /** Call to resolve or reject. */
      id: number
      /** Argument of the tool, or null for no argument. */
      input: Json
      /** Property on the cell's tools object. */
      name: string
      /** Present for no argument or explicit undefined, never for null. */
      omitted?: true
      /** Tool request. */
      type: 'tool'
    }

/** One call to text or image. */
export type Output =
  | {
      /** Image bytes as a data URL. */
      dataUrl: string
      /** Requested resolution. */
      detail: 'auto' | 'high' | 'low' | 'original'
      /** Image output. */
      type: 'image'
    }
  | {
      /** Text as the cell printed it. */
      text: string
      /** Text output. */
      type: 'text'
    }

/** An effect in the cell's most recent report. */
export type CellEvent =
  | Call
  | Output
  | {
      /** JSON value from `cell.emit`, or null when the guest passed none. */
      data: Json
      /** Message name from `cell.emit`. */
      name: string
      /** One-way message in emission order. It never enters `Result.output`. */
      type: 'message'
    }
  | {
      /** Storage key. */
      key: string
      /** Write to storage. */
      type: 'store'
      /** New value. */
      value: Json
    }
  | {
      /** Timer call to discard. */
      id: number
      /** Cancellation from clearTimeout. */
      type: 'timer-cleared'
    }
  | {
      /** Explicit request to yield control. */
      type: 'yield'
    }

/** A guest exception or engine diagnostic. */
export type Failure = {
  /** Exception text or budget diagnostic. */
  message: string
  /** Stack from the cell, when available. */
  stack?: string
}

/** The resource that stopped a run. */
export type Limit = 'fuel' | 'memoryBytes' | 'operations' | 'outputBytes'

type Stop<Status extends string> =
  | {
      /** Only a failed cell includes an error. */
      readonly error?: never
      /** Only a limited cell names a limit. */
      readonly limit?: never
      /** Last successful stop. */
      readonly status: Status
    }
  | {
      /** Uncaught exception or engine diagnostic. */
      readonly error: Failure
      readonly limit?: never
      /** Terminal failure. */
      readonly status: 'failed'
    }
  | {
      readonly error?: never
      /** The engine's fuel or heap ceiling. */
      readonly limit: Extract<Limit, 'fuel' | 'memoryBytes'>
      /** Terminal resource stop. */
      readonly status: 'limited'
    }

/** The stop after one cell operation. Proceed on pause and settle one call at a wait. */
export type State = Stop<'ok' | 'paused' | 'waiting'> & {
  /** New effects only. A pause carries no report. */
  readonly events: readonly CellEvent[]
  /** Outstanding calls across reports, excluding cleared timers. */
  readonly pending: readonly Call[]
}

/** A manually driven cell. Close it even after a failure. */
export type Cell = {
  /** Release the cell. Closing a pending turn discards its session. Idempotent. */
  close(): void
  /** Continue a paused cell for another slice. */
  proceed(): State
  /** Reject an outstanding tool call with an Error inside the cell. */
  reject(options: { id: number; message: string }): State
  /** Fulfill a call or fire a timer. */
  resolve(options: { id: number; value: Json }): State
  /** Copy a paused or waiting cell into an independent byte array. */
  snapshot(): Uint8Array
  /** Most recent stop. */
  readonly state: State
}

/** Cell limits from src/cell/cell.zig. */
export type Limits = {
  /** Each check adds 10,000 fuel to the first 10,000. The sandbox ceiling always applies. */
  maxChecks?: number
  /** Heap size in bytes. The engine reserves at least one MiB. @default 67108864 */
  memoryBytes?: number
  /** Fuel per slice. Zero disables pauses for spawn and selects 10,000 for exec. @default 0 */
  slice?: number
}

/** A filesystem provider resolves paths within its own workspace, including symlinks. */
export type FileRequest =
  | { op: 'list' | 'mkdir' | 'read' | 'remove'; path: string }
  | { data: string; op: 'append' | 'write'; path: string }
  | { from: string; op: 'rename'; to: string }

/** Host grants for built-ins. No filesystem or network access by default. */
export type Sandbox = {
  /** Synchronous string requests from a custom image. Return undefined to deny a request. */
  exchange?: (request: string) => string | undefined
  /** Synchronous workspace. File payloads use base64. Reads return kind and optional data. */
  fs?: {
    /** A scoped provider must complete mutations before returning. */
    provider: (request: FileRequest) => Json
    /** Absolute guest paths. */
    read?: readonly string[]
    /** Absolute guest paths. */
    write?: readonly string[]
  }
}

/** A host tool. A throw or rejection raises `Tool failed` inside the cell. */
export type ActionHandler = (
  input: Json,
  options: { id: number; signal: AbortSignal },
) => Json | Promise<Json>

/**
 * The outcome of every automatic run, fresh or in a session, on the host or in a guest.
 * Host misuse throws `HostError` before the guest starts.
 */
export type Result = {
  /** Text and images in emission order, up to the stop. */
  readonly output: readonly Output[]
  /** Only this session turn's writes, with the last value for each key. Empty elsewhere. */
  readonly stored: Readonly<Record<string, Json>>
} & (
  | {
      /** The guest finished. */
      status: 'ok'
    }
  | {
      /** Uncaught guest exception or syntax error. */
      error: Failure
      status: 'failed'
    }
  | {
      /** The guest called an action outside its grants. */
      status: 'denied'
      /** The refused call, such as `fs.readText`. */
      tool: string
    }
  | {
      /** The exhausted budget. */
      limit: Limit
      status: 'limited'
    }
  | {
      /** Caller cancellation, revocation or owner close. */
      status: 'cancelled'
    }
)

/**
 * The sandbox owner can suspend and restore cells. Host failures throw `Errors.HostError`.
 * The host limits each report to 16 MiB. A run permits 16 MiB of output and 256 pending calls.
 * The result counts UTF-8 payloads, at least one byte per chunk, not native object sizes.
 */
export type Cells = {
  /** Resume without dispatch. Rebind only grants from the host's authenticated journal. */
  restore(options: Restore): Cell
  /** Create or resume a realm for sequential turns. */
  session: {
    /** Allocate a fixed heap and initialize the realm. */
    create(options?: Omit<spawn.Options, 'language'>): Session
    /** Resume a checkpoint without dispatch. Rebind grants from a trusted journal only. */
    restore(options: Restore): Session
  }
  /** Execute the module until it pauses, waits, or ends. */
  spawn(source: string, options?: spawn.Options): Cell
}

type Restore = {
  /** Restrict the saved budget and choose the heap size. */
  limits?: Limits
  /** External grants to bind to the restored realm. @default {} */
  sandbox?: Sandbox
  /** Bytes from a compatible snapshot. */
  snapshot: Uint8Array
}

type Turn = Pick<spawn.Options, 'language'> & {
  /** Restrict fuel within the session caps. Heap size stays fixed. */
  limits?: Omit<Limits, 'memoryBytes'>
}

type ListenerAction<Result> = <Name extends CellEvent['type'] | 'event'>(
  name: Name,
  listener: (event: Name extends 'event' ? CellEvent : Extract<CellEvent, { type: Name }>) => void,
) => Result

/** A persistent realm. Restore an earlier checkpoint after abandonment or a hard failure. */
export type Session = {
  /** Alias for `on`. Returns the same kind of unsubscribe function. */
  addEventListener: ListenerAction<() => void>
  /** Discard the realm and invalidate its turn. Idempotent. */
  close(): void
  /** Active manual or restored turn, or undefined when idle. */
  readonly current: Cell | undefined
  /** Drive one turn exclusively. Its tool grants also restrict nested actions. */
  exec(
    source: string,
    options?: Turn & Pick<exec.Options, 'onEvent' | 'tools' | 'signal'>,
  ): Promise<Result>
  /** Remove the matching name and function, if present. */
  off: ListenerAction<void>
  /**
   * Observe an exec effect by type or use `event` for all effects.
   * Return an idempotent unsubscribe function for this registration only.
   * Each name and function pair runs once in registration order before `onEvent` and dispatch.
   * Additions start with the next event. Closing clears listeners. Snapshots omit them.
   */
  on: ListenerAction<() => void>
  /** Alias for `off`. */
  removeEventListener: ListenerAction<void>
  /** Copy the realm while idle, paused or waiting. */
  snapshot(): Uint8Array
  /** Begin a manual turn. Another turn must wait until this one ends. */
  spawn(source: string, options?: Turn): Cell
}

/** Options for manual execution. */
export declare namespace spawn {
  /** Initial cell inputs. */
  type Options = {
    /** JSON metadata for ALL_TOOLS, independent of the compiled source. @default [] */
    allTools?: Json
    /**
     * Single-use binary inputs by name. The guest calls `take(name)` on `bytes` from
     * `zembed:cell` once per handle. At most 256 handles and 8 MiB of names and bytes.
     * The cell copies them. A snapshot keeps only the handles the guest has not taken.
     */
    bytes?: Readonly<Record<string, Uint8Array>>
    /**
     * Immutable JSON for this cell alone, read as `context` from `zembed:cell`.
     * The host serializes it apart from the source, up to 1 MiB. Snapshots keep it.
     */
    context?: Json
    /** Source syntax. TypeScript requires the typed wasm module. @default 'js' */
    language?: 'js' | 'ts'
    /** Heap and instruction limits. */
    limits?: Limits
    /** Omit to inherit the tool's built-in grants. An empty object removes access. */
    sandbox?: Sandbox
    /** Room for additional writes. @default 1048576 */
    storageBytes?: number
    /** Initial values for load. */
    stored?: Readonly<Record<string, Json>>
  }
}

/** Options for automatic execution. */
export declare namespace exec {
  /** Run with host capabilities. */
  type Options = spawn.Options & {
    /** Receive each event in emission order before the driver dispatches calls. */
    onEvent?: (event: CellEvent) => void
    /** Omit to inherit all tools. An explicit list must include `js`. */
    tools?: readonly string[]
    /** Interrupt waits and check cancellation between slices. */
    signal?: AbortSignal
  }
}

/** Image selection and defaults for manual cells and sessions. */
export type CellOptions = {
  /** Trusted prebuilt image with custom setup scripts. Mutually exclusive with module. */
  image?: WebAssembly.Module
  /**
   * Select the bundled image by tsconfig `lib` name. Node includes Web. `esnext.intl` and
   * `esnext.temporal` add one Intl and Temporal image, which loads only when requested.
   * @default ['esnext']
   */
  lib?: readonly ('esnext' | 'esnext.intl' | 'esnext.temporal' | 'node' | 'web')[]
  /** Per-cell defaults. Explicit caps cannot increase on a run. */
  limits?: Limits
  /** Precompiled module, for example in a Worker without a filesystem. */
  module?: WebAssembly.Module
  /** Maximum built-in grants for manual cells and sessions. */
  sandbox?: Sandbox
  /** Enable type erasure for fresh runs. Defaults to true for bundled images. */
  typescript?: boolean
}
