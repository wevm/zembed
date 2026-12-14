/** @module Compare the two planner ABIs and installed programs against one loopback server. */
// Run from the repository root on Linux with Bun, curl, GNU Wget and Git:
// zig build wasm-net
// zig build-lib -dynamic src/net/bridge.zig -femit-bin=zig-out/libznet.so
// bun tests/network/differential.mjs
import { dlopen, toArrayBuffer } from 'bun:ffi'
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'

const native = dlopen('./zig-out/libznet.so', {
  znet_alloc: { args: ['u32'], returns: 'ptr' },
  znet_free: { args: ['ptr', 'u32'], returns: 'void' },
  znet_plan: { args: ['ptr', 'u32', 'ptr', 'u32'], returns: 'u32' },
})
const wasm = new WebAssembly.Instance(
  new WebAssembly.Module(fs.readFileSync('zig-out/bin/zembed-net.wasm')),
).exports

function plan(vm, input) {
  const cap = 65536
  const bytes = Buffer.from(JSON.stringify(input))
  const view = (ptr, len) => vm.memory
    ? Buffer.from(vm.memory.buffer, ptr, len)
    : Buffer.from(toArrayBuffer(ptr, 0, len))
  const src = vm.znet_alloc(bytes.length)
  const dest = vm.znet_alloc(cap)
  assert.ok(src)
  assert.ok(dest)
  try {
    view(src, bytes.length).set(bytes)
    const n = vm.znet_plan(src, bytes.length, dest, cap)
    assert.ok(n > 0 && n <= cap)
    return view(dest, n).toString()
  } finally {
    vm.znet_free(dest, cap)
    vm.znet_free(src, bytes.length)
  }
}

const root = fs.mkdtempSync(`${process.cwd()}/zig-out/network-`)
const env = {
  GIT_CONFIG_NOSYSTEM: '1', GIT_TERMINAL_PROMPT: '0', HOME: root, PATH: process.env.PATH,
}
const origin = 'https://local.test'
const binary = Buffer.from([0, 255, 13, 10, 128, 65])
const requests = []

function git(args, stdin = Buffer.alloc(0)) {
  const result = Bun.spawnSync(['git', ...args], { cwd: root, env, stdin, timeout: 5000 })
  assert.equal(result.exitCode, 0, result.stderr.toString())
  return result.stdout
}

async function serve(request) {
  const url = new URL(request.url)
  const body = Buffer.from(await request.arrayBuffer())
  const path = url.pathname + url.search
  const headers = request.headers
  requests.push({
    path, method: request.method, body, tag: headers.get('x-test'),
    accept: headers.get('accept'), type: headers.get('content-type'),
  })
  if (path === '/repo/info/refs?service=git-upload-pack') {
    const refs = git(['upload-pack', '--stateless-rpc', '--advertise-refs', 'repo'])
    const prefix = Buffer.from('001e# service=git-upload-pack\n0000')
    return new Response(Buffer.concat([prefix, refs]), {
      headers: { 'Content-Type': 'application/x-git-upload-pack-advertisement' },
    })
  }
  if (path === '/repo/git-upload-pack') {
    return new Response(git(['upload-pack', '--stateless-rpc', 'repo'], body), {
      headers: { 'Content-Type': 'application/x-git-upload-pack-result' },
    })
  }
  if (path === '/sink/git-receive-pack') {
    // Give each ABI a fresh remote so the second push cannot reuse the first one's objects.
    const sink = `sink-${requests.length}`
    git(['init', '--bare', '-q', sink])
    const result = git(['receive-pack', '--stateless-rpc', sink], body)
    assert.deepEqual(git(['-C', sink, 'cat-file', 'blob', 'refs/tags/pushed']), binary)
    return new Response(result, {
      headers: { 'Content-Type': 'application/x-git-receive-pack-result' },
    })
  }
  if (path === '/blocked') {
    return new Response(null, { status: 302, headers: { Location: '//other.test/end' } })
  }
  if (path === '/start') {
    return new Response('ab', { status: 307, headers: { Location: 'end?q=1' } })
  }
  if (path === '/a/start') {
    return new Response(null, { status: 302, headers: { Location: '.././end?q=1' } })
  }
  if (path === '/end?q=1') return new Response(binary)
  return new Response(null, { status: 404 })
}

// Only the planner sees the policy origin. Every socket targets this loopback HTTP port.
const server = Bun.serve({ hostname: '127.0.0.1', port: 0, fetch: serve })
const local = `http://127.0.0.1:${server.port}`

async function drive(vm, options) {
  const plans = []
  const previous = []
  const first = requests.length
  const result = value => ({ plans, requests: requests.slice(first), value })
  for (let i = 0; i <= 10; i++) {
    const raw = plan(vm, {
      hosts: ['local.test'], methods: ['GET', 'POST'], maxRequestBytes: 12,
      maxResponseBytes: 4096, maxRedirects: 2, ...options, previous,
    })
    plans.push(raw)
    const next = JSON.parse(raw)
    if (next.error) return result(next.error)
    assert.equal(new URL(next.url).origin, origin)
    assert.equal(next.url, new URL(next.url).href)
    const response = await fetch(local + next.url.slice(origin.length), {
      method: next.method, headers: next.headers, redirect: 'manual',
      body: next.body ? Buffer.from(next.body, 'hex') : undefined,
      signal: AbortSignal.timeout(5000), proxy: null,
    })
    const data = Buffer.from(await response.arrayBuffer())
    if (data.length > next.maxResponseBytes) return result('host-limit')
    const location = response.headers.get('location')
    if (!location || !next.follow) {
      assert.equal(response.status, 200)
      return result(data)
    }
    previous.push({ status: response.status, bytes: data.length, location })
  }
  assert.fail('Redirect bound exceeded.')
}

async function compare(options, count) {
  const a = await drive(native.symbols, options)
  const b = await drive(wasm, options)
  assert.deepEqual(a, b)
  assert.equal(a.requests.length, count)
  return a
}

async function oracle(options, count) {
  const first = requests.length
  const cmd = options.argv.map(arg => arg.replace(origin, local))
  if (cmd[0] === 'git') cmd.splice(1, 0, '-c', 'protocol.version=0')
  const proc = Bun.spawn(cmd, {
    cwd: root, env, stdin: Buffer.from(options.stdin ?? '', 'hex'),
    stdout: 'pipe', stderr: 'pipe', timeout: 5000,
  })
  const [code, stdout, stderr] = await Promise.all([
    proc.exited, proc.stdout.bytes(), proc.stderr.text(),
  ])
  assert.equal(code, 0, stderr)
  const observed = requests.slice(first)
  const actual = await compare(options, count)
  if (cmd[0] === 'git') {
    // Git accepts any type and prints refs. The planner requests and returns the advertisement.
    assert.equal(observed[0].accept, '*/*')
    observed[0].accept = 'application/x-git-upload-pack-advertisement'
    const ref = git(['-C', 'repo', 'rev-parse', 'refs/tags/test']).toString().trim()
    assert.equal(Buffer.from(stdout).toString(), `${ref}\trefs/tags/test\n`)
    assert.ok(actual.value.includes(`${ref} refs/tags/test`))
  } else {
    assert.deepEqual(actual.value, Buffer.from(stdout))
    assert.deepEqual(actual.value, binary)
  }
  assert.deepEqual(actual.requests, observed)
}

async function run() {
  const end = `${origin}/end?q=1`
  const post = {
    argv: ['curl', '-sSL', '-H', 'X-Test: curl', '-H', 'Content-Type: application/octet-stream',
      '--data-binary', '@-', `${origin}/start`],
    stdin: binary.toString('hex'), maxResponseBytes: 8,
  }
  const request = { method: 'GET', url: end, body: '', headers: [], follow: true }
  const cases = [
    [{ request: { ...request, url: 'https://other.test/' } }, 0, 'denied'],
    [{ request: { ...request, headers: [['Host', 'other.test']] } }, 0, 'denied'],
    [{ argv: ['curl', 'http://local.test/end'] }, 0, 'denied'],
    [{ ...post, stdin: '00f' }, 0, 'invalid'],
    [{ ...post, stdin: '0g' }, 0, 'invalid'],
    [{ ...post, stdin: 'G0' }, 0, 'invalid'],
    [{ ...post, methods: ['GET'] }, 0, 'unsupported'],
    [{ ...post, maxRequestBytes: 5 }, 0, 'limit'],
    [{ argv: ['wget', '-qO-', `${origin}/blocked`] }, 1, 'denied'],
    [{ ...post, maxRedirects: 0 }, 1, 'redirect'],
    [{ ...post, maxRequestBytes: 11 }, 1, 'limit'],
    [{ ...post, maxResponseBytes: 7 }, 2, 'host-limit'],
    [{ request, maxResponseBytes: 6 }, 1, binary],
    [{ request: { ...request, url: `${origin}/a/start` } }, 2, binary],
  ]
  for (const [options, count, expected] of cases) {
    assert.deepEqual((await compare(options, count)).value, expected)
  }
  // The complete plan identifies a journal entry, even when the input uses upper case.
  const upper = await compare({ ...post, stdin: post.stdin.toUpperCase() }, 2)
  for (const raw of upper.plans) assert.equal(JSON.parse(raw).body, post.stdin)
  await oracle(post, 2)
  await oracle({
    argv: ['curl', '-sS', '-T', '-', end], methods: ['PUT'], stdin: binary.toString('hex'),
  }, 1)
  const head = await compare({ argv: ['curl', '-I', end], methods: ['HEAD'] }, 1)
  assert.equal(head.requests[0].method, 'HEAD')
  assert.equal(head.value.length, 0)
  await oracle({ argv: ['wget', '-qO-', '--header=X-Test: wget', `${origin}/start`] }, 2)
  git(['init', '--bare', '-q', 'repo'])
  const oid = git(['-C', 'repo', 'hash-object', '-w', '--stdin'], binary).toString().trim()
  git(['-C', 'repo', 'update-ref', 'refs/tags/test', oid])
  await oracle({ argv: ['git', 'ls-remote', `${origin}/repo`] }, 1)
  // The request packet includes its own four-byte length. No side band means raw pack bytes.
  const want = `want ${oid}\n`
  const input = Buffer.from(`${(4 + want.length).toString(16).padStart(4, '0')}${want}00000009done\n`)
  const rpc = await compare({
    argv: ['git', 'upload-pack', `${origin}/repo`], stdin: input.toString('hex'),
    maxRequestBytes: input.length,
  }, 1)
  assert.equal(rpc.value.subarray(0, 12).toString(), '0008NAK\nPACK')
  git(['init', '--bare', '-q', 'receiver'])
  git(['-C', 'receiver', 'index-pack', '--stdin'], rpc.value.subarray(8))
  assert.deepEqual(git(['-C', 'receiver', 'cat-file', 'blob', oid]), binary)
  assert.deepEqual(rpc.requests[0], {
    method: 'POST', path: '/repo/git-upload-pack', tag: null, body: input,
    type: 'application/x-git-upload-pack-request', accept: 'application/x-git-upload-pack-result',
  })
  const command = `${'0'.repeat(40)} ${oid} refs/tags/pushed\0report-status\n`
  const update = Buffer.from(`${(4 + command.length).toString(16).padStart(4, '0')}${command}0000`)
  const push = Buffer.concat([update, rpc.value.subarray(8)])
  const result = await compare({
    argv: ['git', 'receive-pack', `${origin}/sink`], stdin: push.toString('hex'),
    maxRequestBytes: push.length,
  }, 1)
  assert.equal(result.requests[0].type, 'application/x-git-receive-pack-request')
  assert.ok(result.value.includes('ok refs/tags/pushed\n'))
  process.stdout.write(`${cases.length + 8} cases passed: native, Wasm, curl, wget, Git v0.\n`)
}

try {
  await run()
} finally {
  server.stop(true)
  native.close()
  fs.rmSync(root, { recursive: true, force: true })
}
