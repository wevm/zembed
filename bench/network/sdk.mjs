/** @module Drive the public SDK with one durable claim per loopback exchange. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import * as http from 'node:http'
import { Net, Os } from '../../bindings/ts/src/lite/index.ts'

const [, , port, name, count, path, image] = process.argv
const origin = 'https://local.test'
const request = name === 'post'
  ? {
      argv: ['curl', '-s', '--data-binary', '@-', `${origin}/echo`],
      stdin: Uint8Array.from({ length: 32768 }, (_, i) => i),
    }
  : { argv: ['git', 'ls-remote', '--heads', `${origin}/repo.git`] }

// Only the fixture transport maps the admitted logical origin to a plain loopback socket.
async function fetch(hop) {
  const url = new URL(hop.url)
  assert.equal(url.origin, origin)
  const response = await new Promise((resolve, reject) => {
    const req = http.request({
      agent: false, host: '127.0.0.1', port, path: url.pathname + url.search,
      method: hop.method, signal: hop.signal,
      headers: { ...Object.fromEntries(hop.headers), host: url.host, connection: 'close' },
    }, resolve)
    req.on('error', reject)
    req.end(hop.body)
  })
  const chunks = []
  let length = 0
  for await (const chunk of response) {
    length += chunk.length
    assert.ok(length <= hop.maxResponseBytes)
    chunks.push(chunk)
  }
  assert.equal(length, Number(response.headers['content-length']))
  return {
    body: Buffer.concat(chunks), headers: Object.entries(response.headers),
    protocol: `HTTP/${response.httpVersion}`, reason: response.statusMessage,
    status: response.statusCode,
  }
}

// The SDK returns the advertisement. This fixture consumer implements only v0 head selection.
function heads(bytes) {
  const data = Buffer.from(bytes)
  const prefix = '001e# service=git-upload-pack\n0000'
  assert.equal(data.subarray(0, prefix.length).toString(), prefix)
  let offset = prefix.length
  let output = ''
  while (offset < data.length - 4) {
    const size = Number.parseInt(data.toString('ascii', offset, offset + 4), 16)
    assert.ok(size > 4 && size <= data.length - offset)
    const line = data.toString('utf8', offset + 4, offset + size).split('\0')[0].trimEnd()
    const [oid, ref] = line.split(' ')
    assert.match(oid, /^[0-9a-f]{40}$/)
    if (ref.startsWith('refs/heads/')) output += `${oid}\t${ref}\n`
    offset += size
  }
  assert.equal(data.subarray(offset).toString(), '0000')
  return output
}

using journal = Net.sqlite({ path, owner: 'bench', create: Number(count) })
await using os = await Os.create({
  host: {
    ...journal, binding: `loopback:${port}`, fetch, methods: ['GET', 'POST'],
    module: new WebAssembly.Module(fs.readFileSync(image)),
  },
  limits: { networkRequests: Number(count) },
  permissions: { net: ['local.test'] },
})
const scope = os.scope({ permissions: { net: ['local.test'] } })
let first
const start = process.hrtime.bigint()
for (let i = 0; i < Number(count); i++) {
  const reply = await scope.net.request({ ...request, id: String(i), timeoutMs: 5000 })
  assert.equal(reply.status, 200)
  assert.equal(reply.redirects, 0)
  const output = name === 'post' ? reply.body : heads(reply.body)
  await new Promise((resolve, reject) => {
    process.stdout.write(output, error => error ? reject(error) : resolve())
  })
  if (i === 0) first = process.hrtime.bigint() - start
}
process.stderr.write(`[${first},${process.hrtime.bigint() - start}]\n`)
