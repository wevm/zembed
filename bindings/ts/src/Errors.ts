/**
 * Distinguishes host failures from guest exceptions in a cell report.
 * @module
 */

/** Host operation that failed before the cell could return its next state. */
export type Code =
  | 'busy'
  | 'closed'
  | 'image-setup'
  | 'invalid-image'
  | 'invalid-json'
  | 'invalid-limit'
  | 'invalid-policy'
  | 'invalid-report'
  | 'invalid-snapshot'
  | 'not-paused'
  | 'out-of-memory'
  | 'report-limit'
  | 'session-unavailable'
  | 'timer-limit'
  | 'unknown-call'
  | 'unsupported-language'

/** Thrown by the host, never by guest code. */
export class HostError extends Error {
  /** Stable machine-readable reason. */
  readonly code: Code
  /** Error class identifier. */
  override readonly name = 'Errors.HostError'

  constructor(code: Code, message: string) {
    super(message)
    this.code = code
  }
}
