/**
 * Creates a runtime for manual stepping, snapshots and automatic runs.
 * @module
 */
import * as Driver from './internal/Driver.js'
import * as Engine from './internal/Engine.js'
import * as Policy from './internal/Policy.js'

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

type Failure = {
  /** Exception text or budget diagnostic. */
  message: string
  /** Stack from the cell, when available. */
  stack?: string
}

type Stop<Status extends string> =
  | {
      /** Only a failed cell includes an error. */
      readonly error?: never
      /** Last successful stop. */
      readonly status: Status
    }
  | {
      /** Uncaught exception or engine diagnostic. */
      readonly error: Failure
      /** Terminal failure. */
      readonly status: 'failed'
    }

/** The stop after one cell operation. Proceed on pause and settle one call at a wait. */
export type State = Stop<'done' | 'paused' | 'waiting'> & {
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
  /** Total interrupt budget, or zero for unlimited. @default 1000000 */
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
  /** Journal sources return milliseconds. */
  clock?: { monotonic: () => number; wall: () => number }
  /** Names to copy into the synthetic environment at start. */
  env?: readonly string[]
  /** Synchronous workspace. File payloads use base64. Reads return kind and optional data. */
  fs?: {
    /** A scoped provider must complete mutations before returning. */
    provider: (request: FileRequest) => Json
    /** Absolute guest paths. */
    read?: readonly string[]
    /** Absolute guest paths. */
    write?: readonly string[]
  }
  /** Exact hostnames for simple HTTPS GET. */
  net?: { allow: readonly string[] }
  /** Keep cryptographic draws separate from Math.random. */
  random?: { bytes: (length: number) => Uint8Array; number: () => number }
}

/** A host tool. A throw or rejection raises `Tool failed` inside the cell. */
export type Tool = (
  input: Json,
  options: { id: number; signal: AbortSignal },
) => Json | Promise<Json>

/** Output and final storage across every stop of an automatic run. */
export type Result = Stop<'done'> & {
  /** Text and images in emission order. */
  output: readonly Output[]
  /** Only this turn's writes, with the last value for each key. */
  stored: Readonly<Record<string, Json>>
}

/**
 * One wasm instance shared by independent cells. Host failures throw `Errors.HostError`.
 * The host limits each report to 16 MiB. A run permits 16 MiB of output and 256 pending calls.
 * The result counts UTF-8 payloads, at least one byte per chunk, not native object sizes.
 */
export type Runtime = {
  /** Drive a cell to completion. Aborting rejects with the signal's reason. */
  exec(options: exec.Options): Promise<Result>
  /** Resume without dispatch. Rebind only grants from the host's authenticated journal. */
  restore(options: Restore): Cell
  /** Create or resume a realm for sequential turns. */
  sessions: {
    /** Allocate a fixed heap and initialize the realm. */
    open(options?: Omit<spawn.Options, 'language' | 'source'>): Session
    /** Resume a checkpoint without dispatch. Rebind grants from a trusted journal only. */
    restore(options: Restore): Session
  }
  /** Execute the module until it pauses, waits, or ends. */
  spawn(options: spawn.Options): Cell
}

type Restore = {
  /** Restrict the saved budget and choose the heap size. */
  limits?: Limits
  /** External grants to bind to the restored realm. @default {} */
  sandbox?: Sandbox
  /** Bytes from a compatible snapshot. */
  snapshot: Uint8Array
}

type Turn = Pick<spawn.Options, 'language' | 'source'> & {
  /** Restrict fuel within the session caps. Heap size stays fixed. */
  limits?: Omit<Limits, 'memoryBytes'>
}

/** A persistent realm. Restore an earlier checkpoint after abandonment or a hard failure. */
export type Session = {
  /** Discard the realm and invalidate its turn. Idempotent. */
  close(): void
  /** Active manual or restored turn, or undefined when idle. */
  readonly current: Cell | undefined
  /** Drive one turn exclusively, with the runtime's tools unless narrowed. */
  exec(options: Turn & Pick<exec.Options, 'onEvent' | 'signal' | 'tools'>): Promise<Result>
  /** Copy the realm while idle, paused or waiting. */
  snapshot(): Uint8Array
  /** Begin a manual turn. Another turn must wait until this one ends. */
  spawn(options: Turn): Cell
}

/** Options for manual execution. */
export declare namespace spawn {
  /** Initial cell inputs. */
  type Options = {
    /** JSON metadata for ALL_TOOLS, independent of the compiled source. @default [] */
    allTools?: Json
    /** Source syntax. TypeScript requires the typed wasm module. @default 'js' */
    language?: 'js' | 'ts'
    /** Heap and instruction limits. */
    limits?: Limits
    /** Omit to inherit the runtime's built-in grants. An empty object removes access. */
    sandbox?: Sandbox
    /** Module source with optional top-level await. */
    source: string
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
    /** Interrupt waits and check cancellation between slices. */
    signal?: AbortSignal
    /** Own properties only. A missing name rejects its call in the cell. */
    tools?: Readonly<Record<string, Tool>>
  }
}

/**
 * Load the bundled wasm module or instantiate the supplied one.
 * @example
 * ```ts
 * // Run a JavaScript module.
 * import { Runtime } from 'zembed'
 * const runtime = await Runtime.create()
 * const result = await runtime.exec({ source: 'text(42)' })
 * ```
 */
export async function create(options: create.Options = {}): Promise<Runtime> {
  const defaults = Policy.defaults(options)
  const engine = await Engine.create(defaults)
  return {
    exec: async (options) => Driver.run(engine.spawn, Policy.resolve(defaults, options)),
    restore: engine.restore,
    sessions: engine.sessions,
    spawn: (options) => engine.spawn(Policy.resolve(defaults, options)),
  }
}

/** Runtime configuration. */
export declare namespace create {
  /** Select the wasm module. */
  type Options = {
    /** Trusted prebuilt image with custom setup scripts. Mutually exclusive with module. */
    image?: WebAssembly.Module
    /** Select the bundled image. Node includes Web. @default ['esnext'] */
    lib?: readonly ('esnext' | 'node' | 'web')[]
    /** Per-cell defaults. Explicit caps cannot increase on a run. */
    limits?: Limits
    /** Precompiled module, for example in a Worker without a filesystem. */
    module?: WebAssembly.Module
    /** Maximum built-in grants. Omit to let each run supply its own. */
    sandbox?: Sandbox
    /** Maximum tool registry. An explicit run registry can only select existing handlers. */
    tools?: Readonly<Record<string, Tool>>
    /** Load the bundle with TypeScript support. @default false */
    typescript?: boolean
  }
}
