/** @module Sample the same SDK POST loop outside the timing run. */
import * as child from 'node:child_process'
import * as fs from 'node:fs'
import * as util from 'node:util'
import { fixture } from './fixture.mjs'

const cache = '.zig-cache/network'
const dir = fs.mkdtempSync(`${cache}/profile-`)
const server = await fixture(dir)
const exec = util.promisify(child.execFile)
const images = [process.argv[2], 'zig-out/bin/zembed-net.wasm']
const count = 250
try {
  for (const index of [0, 1, 1, 0]) {
    const db = `${dir}/${crypto.randomUUID()}.db`
    const profile = `${index}.cpuprofile`
    const { stdout } = await exec(process.execPath, [
      '--cpu-prof', '--cpu-prof-interval=100', `--cpu-prof-dir=${cache}`,
      `--cpu-prof-name=${profile}`, `${cache}/sdk.mjs`, String(server.port),
      'post', String(count), db, images[index],
    ], { encoding: 'buffer', env: { LC_ALL: 'C' }, timeout: 30000, maxBuffer: 10 << 20 })
    server.check('post', count, stdout)
    const { nodes } = JSON.parse(fs.readFileSync(`${cache}/${profile}`, 'utf8'))
    const hits = { image: images[index], count, wasm: 0, journal: 0, all: 0 }
    for (const { callFrame, hitCount } of nodes) {
      hits.all += hitCount
      if (callFrame.url.startsWith('wasm:')) hits.wasm += hitCount
      if (['claim', 'finish'].includes(callFrame.functionName)) hits.journal += hitCount
    }
    process.stdout.write(`${JSON.stringify(hits)}\n`)
  }
} finally {
  await server.close()
  fs.rmSync(dir, { recursive: true })
}
