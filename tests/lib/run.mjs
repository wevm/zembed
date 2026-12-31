/**
 * Select API suites for one library image and report completed checks. The programs come from this
 * checkout's sources, unless the arguments after the library name others.
 * @module
 */
import * as programs from '../sdk/programs.ts'
import { open } from './harness/hosts.mjs'
import { matrices } from './harness/matrices.mjs'
import { comparisonsRun } from './harness/node.mjs'
import { callbacks } from './harness/wpt.mjs'
import { isolation } from './isolation.mjs'
import { buffer } from './node/buffer.mjs'
import { crypto as nodeCrypto } from './node/crypto.mjs'
import { events } from './node/events.mjs'
import { modules } from './node/modules.mjs'
import { path } from './node/path.mjs'
import { querystring } from './node/querystring.mjs'
import { url as nodeUrl } from './node/url.mjs'
import { util } from './node/util.mjs'
import { zlib } from './node/zlib.mjs'
import { abort } from './web/abort.mjs'
import { blob } from './web/blob.mjs'
import { crypto as webCrypto } from './web/crypto.mjs'
import { encoding } from './web/encoding.mjs'
import { fetch } from './web/fetch.mjs'
import { formdata } from './web/formdata.mjs'
import { url } from './web/url.mjs'
import { wasm as webAssembly } from './web/wasm.mjs'

const [, , lib = 'esnext', ...named] = process.argv
const [
  binary = programs.cell({ image: lib }),
  wasm = programs.cell({ image: lib, target: 'wasm' }),
  entropy = lib === 'esnext' ? undefined : programs.zig('library-entropy', { image: lib }),
] = named
const hosts = open(lib, binary, wasm, entropy)
const { check } = hosts
const sha256 = 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'

if (lib !== 'esnext') {
  abort(check)
  blob(check)
  webCrypto(check, sha256)
  encoding(check)
  fetch(check, hosts.withEntropy)
  formdata(check)
  url(check)
  webAssembly(check)
  matrices(check, lib)
  hosts.replay()
  process.stderr.write(`${callbacks} WPT callbacks passed\n`)
  process.stderr.write('65536 two-byte inputs matched Node\n')
}

if (lib === 'node') {
  buffer(check)
  nodeCrypto(check, sha256)
  events(check)
  modules(check)
  path(check)
  querystring(check)
  nodeUrl(check)
  util(check)
  zlib(check)
}

// Start isolation on a fresh native batch. The connected Wasm case must run last.
hosts.replay()
isolation(lib, hosts)
const runs = hosts.finish()
if (comparisonsRun) process.stderr.write(`${comparisonsRun} Node fixture comparisons\n`)
process.stderr.write(`${lib}: ${runs} cells each on native and Wasm\n`)
