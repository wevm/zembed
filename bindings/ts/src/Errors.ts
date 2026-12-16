/**
 * Distinguishes host failures from guest exceptions in a cell report, and lets an action
 * reject a call with a message for the guest.
 * @module
 */

/** Host operation that failed before the cell could return its next state. */
export type Code =
  | 'busy'
  | 'closed'
  | 'diverged'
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
  | 'stale-snapshot'
  | 'timer-limit'
  | 'unanswered'
  | 'unknown-call'
  | 'unsupported-language'

/**
 * Thrown by an action handler to reject a call with this message. The guest receives the
 * message verbatim, so it must hold no private host details. Other throws reach the guest as
 * `Tool failed`.
 */
export class ActionError extends Error {
  /** Error class identifier. */
  override readonly name = 'Errors.ActionError'
}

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
