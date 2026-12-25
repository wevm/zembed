/**
 * Raises the error of a C ABI status by the contract's `errors` table, as every SDK does. A
 * runtime call raises `Runtime.HostError` and a cell call `Errors.HostError`.
 * @module
 */
import * as Errors from '../Errors.js'
import { HostError } from '../Runtime.js'
import * as Abi from './Abi.js'
import type * as Core from './Core.js'

const other = Abi.statuses.indexOf('other') as keyof typeof Abi.errors

/**
 * The error of a failed status. A cell call raises the cell's code, and a runtime call raises
 * its own unless the table names the cell's. An unknown status reads as `other`.
 */
export function of(status: number, cell = false): Errors.HostError | HostError {
  const reason = Abi.incompatibilities[status as keyof typeof Abi.incompatibilities]
  if (reason) return new Errors.IncompatibleError(reason)
  const error = Abi.errors[status as keyof typeof Abi.errors] ?? Abi.errors[other]
  if (!cell && error.host) return new HostError(error.host)
  return new Errors.HostError(error.cell, error.message)
}

/** The error of the status `name`, as {@link of} raises it. */
export function named(name: Core.Status, cell = false) {
  return of(Abi.statuses.indexOf(name), cell)
}
