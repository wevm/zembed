/**
 * Stage the filesystem, mount guard and both syntax variants of each library.
 * @module
 */
import * as Fs from 'node:fs/promises'

const destination = new URL('../src/internal/', import.meta.url)
await Fs.mkdir(destination, { recursive: true })
for (const name of [
  'zembed-fs.wasm',
  'zembed-jobs.wasm',
  'zembed-mount.wasm',
  'zembed-net.wasm',
  'zembed-python.wasm',
  'zembed-recovery.wasm',
  'zembed-recovery-cell.wasm',
  'zembed-recovery-programs.wasm',
  'zembed-sh.wasm',
  'zembed-shell-checkpoint.wasm',
  'zembed-store.wasm',
]) {
  await Fs.copyFile(
    new URL(`../../../zig-out/bin/${name}`, import.meta.url),
    new URL(name, destination),
  )
}
for (const lib of ['', 'web', 'node']) {
  for (const syntax of ['', '-ts']) {
    const source = `../../../zig-out/${lib}/bin/zembed-cell${syntax}.wasm`
    const name = `zembed-cell${lib ? `-${lib}` : ''}${syntax}.wasm`
    await Fs.copyFile(new URL(source, import.meta.url), new URL(name, destination))
  }
}
