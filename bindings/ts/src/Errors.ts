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
  | 'incompatible'
  | 'invalid-image'
  | 'invalid-json'
  | 'invalid-limit'
  | 'invalid-locale'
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
  override readonly name: 'Errors.HostError' | 'Errors.IncompatibleError' = 'Errors.HostError'

  constructor(code: Code, message: string) {
    super(message)
    this.code = code
  }
}

/** Why a restore refused a checkpoint: its format, spec version or engine fingerprint. */
export type Incompatibility = 'fingerprint' | 'format' | 'spec-version'

/**
 * Thrown by a restore when another release wrote the checkpoint. Nothing ran. `reason` names
 * the field that differs, as the sandbox's versioning spec defines it.
 */
export class IncompatibleError extends HostError {
  /** Error class identifier. */
  override readonly name = 'Errors.IncompatibleError'
  /** The checkpoint's format, spec version or engine fingerprint differs from this build's. */
  readonly reason: Incompatibility

  constructor(reason: Incompatibility) {
    super('incompatible', `The checkpoint has another ${reason.replace('-', ' ')}.`)
    this.reason = reason
  }
}
