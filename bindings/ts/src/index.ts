/**
 * Hosts private files and JavaScript cells on WebAssembly.
 * @module
 */
export * as Errors from './Errors.js'
export type * as Files from './Files.js'
export * as Os from './Os.js'
export type {
  Call,
  Cell,
  CellEvent,
  CellOptions,
  FileRequest,
  Json,
  Limits,
  Output,
  Providers,
  Result,
  Session,
  State,
  Tool,
} from './Cell.js'

/** Private volume and guest permissions on OS creation and restore. */
export type Permissions = import('./Files.js').Permissions & import('./Cell.js').Permissions
