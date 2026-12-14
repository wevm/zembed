/** Run IndexedDB in Chrome and merge each page's precise V8 coverage into Vitest. @module */
import * as Child from 'node:child_process'
import Events from 'node:events'
import * as Files from 'node:fs'
import * as Fs from 'node:fs/promises'
import * as Http from 'node:http'
import * as Module from 'node:module'
import * as Os from 'node:os'
import * as Path from 'node:path'
import * as Stream from 'node:stream'

const storeUrl = new URL('../src/stores/IndexedDb.ts', import.meta.url)

type Script = { url: string; functions: readonly unknown[] }
type Response = {
  error?: { message: string }
  id?: number
  method?: string
  params?: { targetId?: string }
  result: {
    processInfo: readonly { id: number; type: string }[]
    result: Script[]
    sessionId: string
    targetId: string
  }
}

// Chrome frames DevTools JSON with NUL on its private pipes. Commands run in order.
async function* messages(input: Stream.Readable) {
  let rest = ''
  for await (const chunk of input.setEncoding('utf8')) {
    const parts = (rest + chunk).split('\0')
    rest = parts.pop() ?? ''
    for (const message of parts) yield JSON.parse(message) as Response
  }
  throw new Error('Chrome closed the DevTools pipe')
}

function connect(child: Child.ChildProcess) {
  const [, , , output, input] = child.stdio
  if (!(output instanceof Stream.Writable) || !(input instanceof Stream.Readable))
    throw new Error('Chrome needs DevTools pipes')
  const replies = messages(input)
  let id = 0
  let sessionId: string | undefined

  const send = async (method: string, params: Record<string, unknown> = {}) => {
    if (method.startsWith('Target.') || method.startsWith('SystemInfo.')) sessionId = undefined
    output.write(JSON.stringify({ id: ++id, method, params, sessionId }) + '\0')
    for (;;) {
      const { done, value } = await replies.next()
      if (done) throw new Error('Missing DevTools reply')
      if (value.id !== id) continue
      if (value.error) throw new Error(value.error.message)
      sessionId ??= value.result.sessionId
      return value.result
    }
  }

  async function crash(targetId: string) {
    // Page.crash can stall in the crash reporter. Kill only this test browser's renderers.
    const { processInfo } = await send('SystemInfo.getProcessInfo')
    for (const entry of processInfo) {
      if (entry.type === 'renderer' && entry.id > 1) process.kill(entry.id, 'SIGKILL')
    }
    for (;;) {
      const { done, value: event } = await replies.next()
      if (done) throw new Error('Missing renderer crash')
      if (event.method === 'Target.targetCrashed' && event.params?.targetId === targetId) return
    }
  }

  return { crash, send }
}

type Run = { phases: readonly ('seed' | 'reload' | 'reopen' | 'restart')[]; server: Http.Server }

async function exercise(child: Child.ChildProcess, options: Run) {
  const { phases, server } = options
  const address = server.address()
  if (!address || typeof address === 'string') throw new Error('missing-port')
  const url = `http://127.0.0.1:${address.port}/`
  const { crash, send } = connect(child)
  await send('Target.setDiscoverTargets', { discover: true })
  let targetId: string | undefined

  for (const phase of phases) {
    if (phase !== 'reload') {
      if (targetId) {
        await crash(targetId)
        await send('Target.closeTarget', { targetId })
      }
      const next = await send('Target.createTarget', { url: 'about:blank' })
      expect(next.targetId).not.toBe(targetId)
      targetId = next.targetId
      await send('Target.attachToTarget', { flatten: true, targetId })
      await send('Profiler.enable')
      await send('Profiler.startPreciseCoverage', { callCount: true, detailed: true })
    }
    const completion = Events.once(server, 'result')
    if (phase === 'reload') await send('Page.reload')
    else await send('Page.navigate', { url: phase === 'seed' ? url : `${url}${phase}` })
    const [text] = await completion
    expect(text).toMatch(new RegExp(`^PASS ${phase}:`))
    process.stdout.write(`${text}\n`)

    const { result } = await send('Profiler.takePreciseCoverage')
    const script = result.find((entry) => entry.url === `${url}store?${phase}`)
    if (!script?.functions.length) throw new Error(`Missing Chrome coverage: ${phase}`)
    // Vitest strips types with the same Node API for subprocess coverage. Keep all offsets.
    const dir = process.env.NODE_V8_COVERAGE
    if (dir) {
      await Fs.mkdir(dir, { recursive: true })
      const result = [{ ...script, url: storeUrl.href }]
      await Fs.writeFile(
        Path.join(dir, `chrome-${address.port}-${phase}.json`),
        JSON.stringify({ result }),
      )
    }
  }
}

async function serve(page: string) {
  const root = Files.existsSync('dist/lite/index.js') ? 'dist' : 'src'
  const store = Module.stripTypeScriptTypes(await Fs.readFile(storeUrl, 'utf8'))
  let phase = 'seed'
  const server = Http.createServer((request, response) => {
    const path = request.url ?? ''
    if (path === '/' || path === '/reopen' || path === '/restart') {
      response.setHeader('Content-Type', 'text/html')
      // Give each page a fresh script ID. Chrome otherwise loses block counts on reload.
      if (path !== '/') phase = path.slice(1)
      response.end(`<script type="importmap">{"imports":{
          "zembed/lite":"/sdk/lite/index.js",
          "zembed/programs":"/sdk/programs/index.js",
          "zembed/stores":"/store?${phase}"
        }}</script>
        <body><script type="module">
        import('/test/${page}.js').then(() => document.body.textContent, error => error.stack)
          .then(body => fetch('/result', { method: 'POST', body }))
        </script></body>`)
      phase = 'reload'
    } else if (request.url === '/result') {
      let text = ''
      request.setEncoding('utf8').on('data', (chunk) => {
        text += chunk
      })
      request.on('end', () => {
        response.end()
        server.emit('result', text)
      })
    } else if (path.startsWith('/store?')) {
      response.setHeader('Content-Type', 'text/javascript')
      response.end(store)
    } else if (path === '/examples/indexed.js' || path === `/test/${page}.js`) {
      asset(response, path.slice(1, -3) + '.ts')
    } else if (/^\/sdk\/(?:[\w-]+\/)*[\w-]+\.(js|wasm)$/.test(path)) {
      const file = root + path.slice(4)
      asset(response, root === 'src' ? file.replace(/\.js$/, '.ts') : file)
    } else response.writeHead(404).end()
  })
  server.listen(0, '127.0.0.1')
  await Events.once(server, 'listening')
  return server
}

function asset(response: Http.ServerResponse, file: string) {
  Files.readFile(file, (error, bytes) => {
    if (error) return response.writeHead(404).end()
    response.setHeader(
      'Content-Type',
      file.endsWith('.wasm') ? 'application/wasm' : 'text/javascript',
    )
    response.end(file.endsWith('.ts') ? Module.stripTypeScriptTypes(bytes.toString()) : bytes)
  })
}

async function runChrome(profile: string, options: Run) {
  const chrome =
    process.env.CHROME ??
    (process.platform === 'darwin'
      ? '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
      : 'google-chrome')
  const child = Child.spawn(
    chrome,
    ['--headless', '--no-first-run', '--remote-debugging-pipe', `--user-data-dir=${profile}`],
    { killSignal: 'SIGKILL', stdio: ['ignore', 'ignore', 'pipe', 'pipe', 'pipe'], timeout: 20000 },
  )
  let diagnostics = ''
  child.stderr?.on('data', (chunk) => {
    diagnostics += chunk
  })
  const closed = Events.once(child, 'close')
  try {
    await Promise.race([
      exercise(child, options),
      closed.then(() => {
        throw new Error(diagnostics)
      }),
    ])
  } finally {
    // A clean shutdown could flush writes that the page reported as committed.
    child.kill('SIGKILL')
    await closed.catch(() => undefined)
  }
}

test.each(['indexedDb', 'indexedRestore'])(
  '%s survives reload, renderer crash and browser restart',
  async (page) => {
    const profile = await Fs.mkdtemp(Path.join(Os.tmpdir(), 'zembed-chrome-'))
    let server: Http.Server | undefined
    try {
      server = await serve(page)
      await runChrome(profile, { phases: ['seed', 'reload', 'reopen'], server })
      await runChrome(profile, { phases: ['restart'], server })
    } finally {
      server?.close()
      server?.closeAllConnections()
      await Fs.rm(profile, { force: true, maxRetries: 3, recursive: true })
    }
  },
  50000,
)
