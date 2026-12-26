/**
 * Describes manual cells, their effects and checkpoints, and JavaScript sessions.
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
      /**
       * The stable operation ID: the run's `id`, the call number of each enclosing call from
       * the root, then this call's number, joined by `/`. A replay, a restored checkpoint and a
       * takeover issue the same ID. Send it to the hand that runs the call, which deduplicates
       * by it. Set on pending calls and call events, never on recorded answers.
       */
      operationId?: string
      /** Tool request. */
      type: 'tool'
    }

/**
 * One settled call of a deterministic cell, as `takeAnswers` returns it. Store answers as JSON
 * and pass them to `spawn` to rerun the cell to the same stop. A synchronous tool call is an
 * answer with `sync: true`, in order with the others. Its call has id 0 and the name
 * `tool.action`, and a failed one records the message `Tool failed`. The `Date` and
 * `performance.now()` reads between two other answers form one answer with the call type
 * `clock`. Node file calls record `fs.sync` answers. Crypto bytes draw from the seed.
 * Keep synchronous `js.leaf` entries with the completed child's `js.exec` answer. They
 * reserve the IDs of the child's requests. Use a checkpoint for an unfinished child.
 */
export type Answer =
  | {
      /** The call as the cell made it. */
      call: Call
      /** Clock the host passed with the answer, if any. */
      now?: number
      /** Present for a synchronous tool call, which a replay answers without the tool. */
      sync?: true
      /** Value the call resolved with. Null for a timer. */
      value: Json
    }
  | {
      /** The call as the cell made it. */
      call: Call
      /** Error message the call rejected with. */
      message: string
      /** Clock the host passed with the answer, if any. */
      now?: number
      /** Present for a synchronous tool call, which a replay answers without the tool. */
      sync?: true
    }
  | {
      /** A run of clock reads, which a replay returns to the same reads in order. */
      call: { type: 'clock' }
      /** Never set on a clock run. */
      sync?: never
      /**
       * Each reading as `[milliseconds, count]`: whole milliseconds since the Unix epoch, and the
       * consecutive reads that returned it. A busy loop adds about one reading per millisecond.
       */
      value: [number, number][]
    }

/**
 * One item of content for the model, from `text`, `image`, `audio`, `generatedImage` or
 * `content`.
 */
export type Output =
  | {
      /** Audio bytes as a base64 data URL. */
      dataUrl: string
      /** Audio output. */
      type: 'audio'
    }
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

/**
 * One `console` call. Its arguments join with spaces: strings as written, errors by stack and
 * other values as `text` prints them.
 */
export type Log = {
  /** The `console` method the guest called. */
  level: 'debug' | 'error' | 'info' | 'log' | 'warn'
  /** The joined arguments. */
  text: string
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
  | (Log & {
      /** A `console` line. It shares the output budget and enters `Result.logs`. */
      type: 'log'
    })
  | {
      /** Text from `notify`, as `text` prints the value. */
      text: string
      /** A notice for the model. It shares the output budget but never enters a result. */
      type: 'notice'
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
  /**
   * The top-level `return` value, or else the last expression statement's value. Set only when
   * `status` is `'ok'` and the run produced a value JSON can represent.
   */
  readonly value?: Json
}

/** One recorded resolution or rejection of a pending call, in delivery order. */
export type Reply = {
  /** ID from this checkpoint's pending set. */
  id: number
  /** Optional deterministic clock advance in milliseconds. */
  now?: number
} & ({ message?: never; value: Json } | { message: string; value?: never })

/** Inputs to restore a clean wait. */
export type Recovery = {
  /** Authenticated bytes from `cell.checkpoint()`. */
  checkpoint: Uint8Array
  /** Deliver these replies on the first `next()`. Omit to inspect the saved wait. */
  replies?: readonly Reply[]
}

/**
 * A cell the host drives by hand, with `next()` or with `for await`. Close it even after a
 * failure.
 *
 * `next()` and the loop proceed through pauses and run the tools and timers the runtime
 * supplies. They stop only when every pending call is the host's. Save a standalone cell at
 * that wait with `checkpoint()`. Answer at least one call before the next pass. Leaving early
 * closes the cell, and `result` holds the outcome once the cell ends.
 *
 * With a store, a synchronous write can outlive `resolve`, `reject` or `proceed`. Reading the
 * returned report or `state` throws `busy` until publication. Await `next()` before reading.
 */
export type Cell = AsyncIterable<State, Result, undefined> &
  Disposable & {
    /**
     * Copy a standalone cell at a wait returned by `next()`. Includes its accumulated result,
     * remaining limits and unread answers. Authenticate the bytes before restoring them.
     * Without a store, the bytes carry private files and edits over versioned read-only mounts.
     * With a store, restore requires the same committed roots. Live writable mounts refuse.
     */
    checkpoint(): Promise<Uint8Array>
    /** Release the cell. Closing a pending turn discards its session. Idempotent. */
    close(): void
    /**
     * Run the runtime's tools and timers until every pending call is the host's, then return the
     * state, or undefined once the cell ends and `result` holds its outcome. Answer at least one
     * call before the next `next`, or it throws `unanswered` and closes the cell.
     */
    next(): Promise<State | undefined>
    /** Continue a paused cell for another slice. */
    proceed(): State
    /**
     * Reject an outstanding tool call with an Error inside the cell. `now` moves a deterministic
     * cell's clock first, in milliseconds since the Unix epoch. Other cells ignore it.
     */
    reject(options: { id: number; message: string; now?: number }): State
    /**
     * Fulfill a call or fire a timer. `now` moves a deterministic cell's clock first, in
     * milliseconds since the Unix epoch. The clock never runs backwards. Other cells ignore it.
     */
    resolve(options: { id: number; value: Json; now?: number }): State
    /** The outcome once `next()` returns undefined or `for await` ends, or undefined before. */
    readonly result: Result | undefined
    /**
     * Copy a paused or waiting cell into an independent byte array. Throws `busy` while a
     * supplied call, timer or store publication runs.
     */
    snapshot(): Uint8Array
    /** Most recent stop. */
    readonly state: State
    /**
     * Remove and return the answers settled since the last take, oldest first, including the
     * loop's and those a replay settled. Empty unless the cell is deterministic.
     */
    takeAnswers(): Answer[]
  }

/** Cell limits from src/cell/cell.zig. */
export type Limits = {
  /** Each check adds 10,000 fuel to the first 10,000. The runtime ceiling always applies. */
  maxChecks?: number
  /** Heap size in bytes. The engine reserves at least one MiB. @default 67108864 */
  memoryBytes?: number
  /** Fuel per slice. Zero disables pauses for spawn and selects 10,000 for exec. @default 0 */
  slice?: number
}

/**
 * A host tool. A throw raises `Tool failed` in the cell, and an `Errors.ActionError` raises its
 * message.
 */
export type ActionHandler = (
  input: Json,
  options: { id: number; signal: AbortSignal },
) => Json | Promise<Json>

/**
 * The outcome of every automatic run, fresh or in a session, on the host or in a guest.
 * Host misuse throws `HostError` before the guest starts.
 */
export type Result = {
  /**
   * `console` lines in emission order, up to the stop. They share the output budget and never
   * enter `output`. Empty after cancellation.
   */
  readonly logs: readonly Log[]
  /** Text, images and audio in emission order, up to the stop. */
  readonly output: readonly Output[]
  /** Only this session turn's writes, with the last value for each key. Empty elsewhere. */
  readonly stored: Readonly<Record<string, Json>>
} & (
  | {
      /** The guest finished. */
      status: 'ok'
      /**
       * The top-level `return` value, or else the last expression statement's value. Absent
       * when the run produced none, such as `undefined` or a function. Its JSON text shares the
       * output budget.
       */
      value?: Json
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
 * The runtime owner can suspend and restore cells. Host failures throw `Errors.HostError`.
 * The host limits each report to 16 MiB. A run permits 16 MiB of output and 256 pending calls.
 * The result counts UTF-8 payloads, at least one byte per chunk, not native object sizes.
 */
export type Cells = {
  /**
   * Resume without running tools. A checkpoint requires matching grants and workspace and
   * returns the saved wait without repeating events. A raw snapshot adopts the host's grants,
   * reports stored values as `store` events and keeps waiting when nothing is pending.
   */
  restore(options: Restore | Recovery): Cell
  /** Create or resume a realm for sequential turns. */
  session: {
    /** Allocate a fixed heap and initialize the realm. */
    create(options?: Omit<spawn.Options, 'answers' | 'id' | 'typescript'>): Session
    /** Resume a checkpoint without dispatch. Rebind grants from a trusted journal only. */
    restore(options: Restore): Session
  }
  /** Execute the module until it pauses, waits, or ends. */
  spawn(source: string, options?: spawn.Options): Cell
}

/** A shell or Python run uses the same loop, with both streams in the final value. */
export type Script<Streams> = Cell & {
  /** A successful script returns its exit code and both streams, even for a nonzero exit. */
  readonly result: (Result & { value?: Streams }) | undefined
}

/** Manual execution on the runtime owner. */
export type Scripts<Streams, Options extends ScriptOptions = ScriptOptions> = {
  /** Resume at the saved call without starting the interpreter or a tool. */
  restore(options: Recovery): Script<Streams>
  /** Run until a command or tool needs a reply. */
  spawn(source: string, options?: Options): Script<Streams>
}

/** Inputs for manual shell and Python runs. */
export type ScriptOptions = Pick<spawn.Options, 'answers' | 'deterministic' | 'id'> & {
  /** Arguments after the source, including `$0` for the shell. */
  argv?: readonly string[]
  /** Standard input for the script. */
  stdin?: string
}

type Restore = {
  /** Restrict the saved budget and choose the heap size. */
  limits?: Limits
  /** Bytes from a compatible snapshot. */
  snapshot: Uint8Array
}

type Turn = Pick<spawn.Options, 'typescript'> & {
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
     * Settle these answers from `takeAnswers` in order before `spawn` returns, with the same
     * source, options and `deterministic`. Throws `diverged` when the run makes another call
     * or ends first. A sync answer returns its reply to the guest's synchronous tool call, and a
     * changed or missing one throws `diverged`. A clock run returns its readings to the run's
     * clock reads, and a read at another point throws `diverged`. No tool or timer runs during
     * the replay. A waiting first stop reports the values the cell holds as store events, as a
     * restore does, and no other events. Spawn only.
     */
    answers?: readonly Answer[]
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
    /**
     * Repeat the run from the same answers. `Date` reads the runtime's clock in whole
     * milliseconds, never earlier than `startedAt`, a settled call's `now` or an earlier read.
     * `performance.now()` counts from `startedAt`. Each read records its reading in the answers,
     * and a replay returns the recorded readings in order. `Math.random` and crypto bytes draw
     * from `seed`, a nonzero integer. A snapshot keeps the clock and the generator.
     */
    deterministic?: { seed: number | bigint; startedAt: number }
    /**
     * Name the run. Every operation ID of its calls starts with it. A replay with `answers`
     * takes the recorded run's ID and throws `diverged` without one. An ID with `/` throws
     * `unsupported`. A checkpoint keeps it. Defaults to 16 random hex digits.
     */
    id?: string
    /**
     * Erase TypeScript types before the run, or parse plain JavaScript with `false`. Defaults to
     * the runtime's `javascript({ typescript })`, which is true for the bundled modules.
     */
    typescript?: boolean
    /** Heap and instruction limits. */
    limits?: Limits
    /** Room for additional writes. @default 1048576 */
    storageBytes?: number
    /** Initial values for load. */
    stored?: Readonly<Record<string, Json>>
    /**
     * `auto` fires timers inside `for await` and fails a cell that waits with nothing pending.
     * `manual` leaves each timer in `pending` for a harness that owns time and keeps such a cell
     * waiting. @default 'auto'
     */
    timers?: 'auto' | 'manual'
  }
}

/** Options for automatic execution. */
export declare namespace exec {
  /** Run with host capabilities. */
  type Options = Omit<spawn.Options, 'answers'> & {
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
  /**
   * A setup image from `Image.build`. It selects the module of the library it grew from,
   * and every cell restores it. Throws `invalid-image` when the module rejects it.
   */
  image?: Uint8Array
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
  /** Enable type erasure for fresh runs. Defaults to true for bundled images. */
  typescript?: boolean
}
