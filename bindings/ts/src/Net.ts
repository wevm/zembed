/** One-hop HTTPS transport and durable effects for a scoped machine. @module */

/** Effective network access for one view. */
export type Capabilities = {
  /** Exact names that the planner may admit. */
  readonly hosts: readonly string[]
  /** Methods supported by the host, not by guest JavaScript. */
  readonly methods: readonly Method[]
}

/** A host must refuse a different binding or plan for the same id and hop. */
export type Effect = {
  /** Stable transport and service identity, never a credential. */
  readonly binding: string
  /** Zero for the original request. */
  readonly hop: number
  /** Caller identity for the whole exchange. */
  readonly id: string
  /** Exact planner output as JSON, including the hexadecimal request body. */
  readonly plan: string
}

/** Ordered fields, including repeated names. */
export type Headers = readonly (readonly [string, string])[]

/** The host owns destination-specific credentials and persistent storage. */
export type Host = {
  /** Change when the service or credential selection changes. */
  binding: string
  /** Reserve atomically. Return uncertain for pending claims and conflict for changed inputs. */
  claim(
    effect: Effect,
  ): Promise<{ status: 'conflict' | 'fresh' | 'uncertain' } | { status: 'saved'; outcome: Outcome }>
  /** Send exactly one hop without retries or redirects. Bound reads and honor cancellation. */
  fetch(request: Hop): Promise<Reply>
  /** Persist the outcome before resolving. Reject on any conflict. */
  finish(effect: Effect, outcome: Outcome): Promise<void>
  /** Advertise only methods the transport preserves. */
  methods: readonly Method[]
  /** Supply the planner instead of loading the packaged image. */
  module?: WebAssembly.Module
}

/** An approved destination. No guest-supplied redirect policy reaches the transport. */
export type Hop = {
  /** Binary payload. */
  body: Uint8Array
  /** Earlier of the job and exchange deadlines on the performance.now() clock. */
  deadline: number
  /** Ordered request fields. */
  headers: Headers
  /** Remaining response body budget, including redirect bodies. */
  maxResponseBytes: number
  /** Approved verb. */
  method: Method
  /** Aborts on owner close, caller cancellation or timeout. */
  signal: AbortSignal
  /** Approved absolute HTTPS URL. */
  url: string
}

/** Utility methods. JavaScript receives only GET. */
export type Method = 'GET' | 'HEAD' | 'POST' | 'PUT'

/** Direct network operations, independent of installed programs. */
export type Net = {
  /** Return HTTP errors as responses. Policy, transport and journal failures throw Os.HostError. */
  request(options: Request): Promise<Response>
}

/** Journal one hop, never exception text or credentials. */
export type Outcome =
  | { error: 'cancelled' | 'limit' | 'timeout' | 'transport' }
  | { response: Reply }

/**
 * One host response without credentials or other host-only fields.
 * Protocol, reason and all header names and values share a 16,384-byte UTF-8 budget.
 */
export type Reply = {
  /** Raw response body. */
  body: Uint8Array
  /** Preserve up to 64 ordered pairs, including repeated fields. */
  headers: Headers
  /** HTTP protocol version. */
  protocol: string
  /** Status phrase, empty when absent. */
  reason: string
  /** HTTP status code, including non-2xx responses. */
  status: number
}

/** A caller supplies either a direct request or a utility invocation. */
export type Request = {
  /** Absolute job deadline on the performance.now() clock. */
  deadline?: number
  /** Unique exchange identifier up to 256 UTF-8 bytes. Reuse only to resume the same operation. */
  id: string
  /** At most ten. @default 5 */
  maxRedirects?: number
  /** Aggregate request body budget up to 1 MiB. @default 65536 */
  maxRequestBytes?: number
  /** Aggregate response body budget up to 1 MiB. @default 65536 */
  maxResponseBytes?: number
  /** Caller cancellation or job deadline. */
  signal?: AbortSignal
  /** Whole exchange timeout up to 60 seconds. @default 10000 */
  timeoutMs?: number
} & (
  | {
      /** Arguments including the command name. */
      argv: readonly string[]
      /** Binary standard input. */
      stdin?: Uint8Array
      url?: never
    }
  | {
      argv?: never
      /** Binary payload. */
      body?: Uint8Array
      /** Follow authorized redirects. @default false */
      follow?: boolean
      /** Ordered request fields. @default [] */
      headers?: Headers
      /** Explicit HTTP verb. */
      method: Method
      /** Absolute HTTPS URL. */
      url: string
    }
)

/** Final response after any approved redirects. */
export type Response = Reply & {
  /** Number of redirects followed. */
  redirects: number
  /** Final approved URL. */
  url: string
}
