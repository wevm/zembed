/**
 * Stages both modules from the root `zig build wasm wasm-ts` for tests or distribution.
 * @module
 */
import * as Fs from 'node:fs/promises'

const destination = new URL(`../${process.argv[2]}/internal/`, import.meta.url)
await Fs.mkdir(destination, { recursive: true })
await Promise.all(
  ['zembed-cell.wasm', 'zembed-cell-ts.wasm'].map((name) =>
    Fs.copyFile(
      new URL(`../../../zig-out/bin/${name}`, import.meta.url),
      new URL(name, destination),
    ),
  ),
)
