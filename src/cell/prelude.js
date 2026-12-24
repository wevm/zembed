globalThis.__zc_boot = function (g, exit, slot, callHost, settle, imageImport, holds) {
  'use strict'
  let pending = []
  const waiters = new Map()
  slot[12] = waiters
  let output = []
  const values = new Map()
  let writes = []
  const slots = new Map()
  let left
  let order
  // The `zembed` imports, built on first use.
  let imports
  let namespace
  // The `zembed:cell` state and the messages since the last report.
  let cell
  slot[14] = (stored) => {
    for (const entry of JSON.parse(stored)) values.set(entry.key, entry.value)
  }
  slot[11] = (context) => {
    const data = JSON.parse(context)
    if (data.ordered) {
      // Most cells import neither module, so both wait for their first import.
      cell = { data, messages: undefined, sync: data.sync ?? [] }
      order = []
      let active
      let selected
      imports = () => {
        const all = names()
        if (slot[13] === undefined) return all
        if (active !== slot[13]) {
          active = slot[13]
          const view = Object.create(null)
          for (const name of JSON.parse(active)) if (all[name]) view[name] = all[name]
          Object.defineProperty(view, Symbol.toStringTag, { value: 'Module' })
          selected = Object.freeze(view)
        }
        return selected
      }
    }
    if (data.all_tools !== undefined) g.ALL_TOOLS = data.all_tools
    // `search` is a flat tool name, so the global calls it through the proxy.
    if (data.grants?.includes('search')) g.search = (query) => g.tools.search(query)
    left = data.room
    for (const entry of data.stored) values.set(entry.key, entry.value)
    slot[11] = 1
  }
  // The proxy reads `namespace` while it fills.
  const names = () => {
    if (namespace || !cell?.data) return namespace
    namespace = Object.create(null)
    for (const name of cell.data.grants ?? []) namespace[name] = g.tools[name]
    Object.defineProperty(namespace, Symbol.toStringTag, { value: 'Module' })
    return Object.freeze(namespace)
  }
  const module = () => {
    if (cell.module) return cell.module
    const data = cell.data
    // Freeze the plain context tree with an explicit stack.
    const stack = [data.context]
    while (stack.length > 0) {
      const value = stack.pop()
      if (value === null || typeof value !== 'object' || Object.isFrozen(value)) continue
      Object.freeze(value)
      for (const key of Object.keys(value)) stack.push(value[key])
    }
    const exports = Object.create(null)
    exports.context = data.context
    exports.emit = (name, value) => {
      if (typeof name !== 'string' || name === '') throw new TypeError('emit expects a non-empty message name')
      const json = JSON.stringify(value === undefined ? null : value)
      if (json === undefined)
        throw new TypeError(`Unable to emit ${JSON.stringify(name)}. Only plain serializable values can be sent.`)
      slot[5] = true
      overlap()
      order.push('m')
      ;(cell.messages ??= []).push({ data: json, name })
    }
    // A handle holds base64 until its single take. Later snapshots omit it.
    const handles = Object.assign(Object.create(null), data.bytes)
    data.bytes = undefined
    const decode = Uint8Array.fromBase64
    exports.bytes = Object.freeze({
      take(name) {
        if (typeof name !== 'string' || !(name in handles))
          throw new TypeError(`No bytes named ${JSON.stringify(String(name))}. Each handle can be taken once.`)
        const text = handles[name]
        delete handles[name]
        return decode(text)
      },
    })
    Object.defineProperty(exports, Symbol.toStringTag, { value: 'Module' })
    return (cell.module = Object.freeze(exports))
  }
  let yielded = false
  const timeouts = new Map()
  const cleared = []
  const dropped = new Set()
  let nextTimeout = 1

  const overlap = () => {
    slot[5] = true
    if (slot[0] !== undefined) {
      // A numeric count means that the promise slot holds input/promise pairs.
      const pairs = typeof slot[2] === 'number' && slot[3]
      for (let i = 0; i < (pairs ? pairs.length : 2); i += 2) {
        const promise = pairs ? pairs[i + 1] : slot[3]
        if (!promise) continue
        const input = pairs ? pairs[i] : slot[2]
        const call = { id: slot[0] + i / 2, input: input ?? 'null', tool: slot[1] }
        if (input === undefined) call.omitted = true
        if (!slot[4]) {
          pending.push(call)
          if (order) order.push('c')
        }
        waiters.set(call.id, { call, promise })
      }
      slot[0] = slot[2] = slot[3] = undefined
    }
    if (slot[6] !== undefined) {
      const entry = { key: slot[6], value: slot[7] }
      writes.push(entry)
      if (order) order.push('s')
      slots.set(entry.key, entry)
      slot[6] = undefined
    }
  }

  // A synchronous host call that waits on the host takes the next call ID and joins the
  // report as a call. The engine keeps its ID in slot 16 until the answer arrives.
  let blocked
  slot[15] = (text) => {
    const { input, tool } = JSON.parse(text)
    if (typeof tool !== 'string' || typeof input !== 'string') throw new TypeError('Invalid blocked call')
    overlap()
    blocked = { id: slot[11]++, input, tool }
    pending.push(blocked)
    if (order) order.push('c')
    return blocked.id
  }

  const stringify = (value) => {
    if (value === null || (typeof value !== 'object' && typeof value !== 'function')) return String(value)
    try {
      const json = JSON.stringify(value)
      if (json !== undefined) return json
    } catch {}
    return String(value)
  }

  const imageExpects =
    'image expects a non-empty image URL string, an object with image_url and optional detail, or a raw MCP image block'
  const audioExpects = 'audio expects a non-empty audio URL string, an object with audio_url, or a raw MCP audio block'
  // The data URL of a raw MCP image or audio block, with Codex 0.174's messages.
  const block = (value, kind, expects) => {
    if (typeof value.type !== 'string') throw new TypeError(expects)
    if (value.type !== kind) throw new TypeError(`${kind} only accepts MCP ${kind} blocks, got "${value.type}"`)
    if (typeof value.data !== 'string' || value.data === '') throw new TypeError(`${kind} expected MCP ${kind} data`)
    const mime = [value.mimeType, value.mime_type].find((m) => typeof m === 'string' && m !== '')
    return value.data.slice(0, 5).toLowerCase() === 'data:' ? value.data : `data:${mime ?? 'application/octet-stream'};base64,${value.data}`
  }
  // Codex also replaces a PCM WAV clip shorter than 25 ms with a notice. That rule shapes model
  // input, so a harness applies it, and the cell keeps every clip.
  const audio = (value) => {
    let url
    if (typeof value === 'string') url = value
    else if (value !== null && typeof value === 'object' && !Array.isArray(value)) {
      if (value.audio_url !== undefined) {
        if (typeof value.audio_url !== 'string') throw new TypeError(audioExpects)
        url = value.audio_url
      } else url = block(value, 'audio', audioExpects)
    } else throw new TypeError(audioExpects)
    if (url === '') throw new TypeError(audioExpects)
    const colon = url.indexOf(':')
    if (colon < 0 || url.slice(0, colon).toLowerCase() !== 'data')
      throw new TypeError('Tool call failed: invalid audio output. Pass a base64 data URI instead')
    emit({ audio_url: url, type: 'audio' })
  }
  const emit = (item) => {
    slot[5] = true
    if (order) { overlap(); order.push('o') }
    output.push(item)
  }
  const detailOf = (value) => {
    if (value === undefined || value === null) return undefined
    if (typeof value !== 'string') throw new TypeError('image detail must be a string when provided')
    return value
  }

  const image = (value, ...rest) => {
    let detail = detailOf(rest[0])
    let url
    if (typeof value === 'string') url = value
    else if (value !== null && typeof value === 'object' && !Array.isArray(value)) {
      if (value.image_url !== undefined) {
        if (typeof value.image_url !== 'string') throw new TypeError(imageExpects)
        url = value.image_url
        detail = detail ?? detailOf(value.detail)
      } else {
        url = block(value, 'image', imageExpects)
        const meta = value._meta?.['codex/imageDetail']
        detail = detail ?? (['auto', 'low', 'high', 'original'].includes(meta) ? meta : undefined)
      }
    } else throw new TypeError(imageExpects)
    if (url === '') throw new TypeError(imageExpects)
    const colon = url.indexOf(':')
    const scheme = colon < 0 ? '' : url.slice(0, colon).toLowerCase()
    if (scheme === 'http' || scheme === 'https')
      throw new TypeError('Tool call failed: remote image URLs are not supported in tool outputs. Pass a base64 data URI instead')
    if (scheme !== 'data') throw new TypeError('Tool call failed: invalid image output. Pass a base64 data URI instead')
    detail = detail === undefined ? 'high' : detail.toLowerCase()
    if (!['auto', 'low', 'high', 'original'].includes(detail))
      throw new TypeError('image detail must be one of: auto, low, high, original')
    emit({ detail, image_url: url, type: 'image' })
  }

  const generatedImage = (value) => {
    if (value === null || (typeof value !== 'object' && typeof value !== 'function'))
      throw new TypeError('generatedImage expects an image generation result object')
    const hint = value.output_hint
    if (hint !== undefined && typeof hint !== 'string')
      throw new TypeError('generatedImage output_hint must be a string when provided')
    image(value)
    if (hint !== undefined) emit({ text: hint, type: 'text' })
  }

  // One MCP content block, or each block of an iterable, as Codex's `content` maps them.
  const content = (value) => {
    const one = (item) => {
      if (item === null || typeof item !== 'object' || Array.isArray(item))
        throw new TypeError('content expects one MCP ContentBlock')
      if (item.type === 'text' && typeof item.text === 'string') return emit({ text: item.text, type: 'text' })
      if (item.type === 'image') return image(item)
      if (item.type === 'audio') return audio(item)
      throw new TypeError('content expects one MCP ContentBlock')
    }
    if (typeof value === 'string' || typeof value?.[Symbol.iterator] !== 'function') return one(value)
    for (const item of value) one(item)
  }

  // Each console line joins its arguments with spaces: strings as written, others as `text` prints them.
  // An error prints its name and message above its frames, as Node's console does.
  const logs = []
  const shown = (a) => (typeof a === 'string' ? a : a instanceof Error ? [String(a), a.stack].filter(Boolean).join('\n').trimEnd() : stringify(a))
  const log = (level) => (...args) => {
    slot[5] = true
    const text = args.map(shown).join(' ')
    if (order) { overlap(); order.push('l') }
    logs.push({ level, text })
  }
  const notices = []
  // The value of the run's top function, as JSON text, until the report that ends the run.
  let returned

  Object.defineProperty(g, '__zc', {
    value: Object.freeze({
      report() {
        overlap()
        const report = { calls: pending, output }
        pending = []
        output = []
        if (cleared.length > 0) report.cleared = cleared.splice(0)
        if (writes.length > 0) {
          report.stores = writes
          writes = []
          slots.clear()
        }
        if (cell?.messages !== undefined) {
          report.messages = cell.messages
          cell.messages = undefined
        }
        if (logs.length > 0) report.logs = logs.splice(0)
        if (notices.length > 0) report.notices = notices.splice(0)
        if (yielded) report.yield = true
        yielded = false
        if (order) {
          report.order = order.join('')
          order = []
        }
        if (returned !== undefined) report.value = returned
        returned = undefined
        slot[5] = false
        return JSON.stringify(report)
      },
      // Keeps a finished run's value for its report. A value JSON omits, such as a function,
      // leaves none, and one it refuses, such as a BigInt or a cycle, fails the run.
      result(value) {
        let json
        try {
          json = JSON.stringify(value)
        } catch (error) {
          if (!(error instanceof TypeError)) throw error
          throw new TypeError('Unable to return the value. Only plain serializable values can be returned.')
        }
        if (json === undefined) return
        slot[5] = true
        returned = json
      },
      resolve(id, v, failed) {
        if (slot[0] === id || typeof slot[2] === 'number') overlap()
        if (dropped.delete(id)) return true
        const waiter = waiters.get(id)
        if (waiter === undefined) return false
        waiters.delete(id)
        // A file system error reads as its Node code, which the error also carries as `code`.
        if (failed) v = Object.assign(Error(stringify(v)), /^E[A-Z]+$/.test(v) && { code: v })
        if (waiter.timeout !== undefined) {
          timeouts.delete(waiter.timeout)
          waiter.callback()
        } else if (waiter.promise) settle(waiter.promise, v, failed)
        else if (failed) waiter.reject(v)
        else waiter.resolve(v)
        return true
      },
      waiting() {
        overlap()
        const stores = [...own].map(([key, value]) => ({ key, value }))
        const calls = [...waiters.values()].map((w) => w.call)
        if (typeof slot[16] === 'number') calls.push(blocked)
        return JSON.stringify({ calls, output: [], stores })
      },
    }),
  })

  // A tool input with each promise that `holds` finds replaced by its value, as the JSON the
  // host receives. A model often passes an unawaited call's promise, which JSON writes as `{}`.
  // A rejection rejects the copy, so the call never reaches the host.
  const settled = async (input) => {
    for (let round = 0; round < 16; round++) {
      if (!holds(input)) return input
      const found = []
      const text = JSON.stringify([input], (_, v) => v instanceof Promise ? { '\u0000': found.push(v) - 1 } : v)
      const values = await Promise.all(found)
      input = JSON.parse(text, (_, v) => v !== null && typeof v === 'object' && '\u0000' in v ? values[v['\u0000']] : v)[0]
    }
    throw new TypeError('A tool input still holds a promise after 16 rounds of waiting')
  }
  // The action handler of the last tool name read. Each new name replaces it.
  let named
  let actions
  // `tools` names every tool. A tool is callable for a flat name, as in
  // `tools.exec_command(input)`. Its properties call actions, as in `tools.fs.readFile(path)`.
  g.tools = new Proxy({}, {
    get(_, name) {
      if (typeof name !== 'string' || (order && name === 'then')) return undefined
      if (names()?.[name]) return namespace[name]
      const invoke = (input) => {
        const id = slot[11]++
        try {
          const promise = callHost(id, name, input)
          if (promise) return promise
          // The call takes its ID once its input settles, so the host sees each call once.
          if (holds(input)) {
            slot[11]--
            return settled(input).then((value) => slot[8][name](value))
          }
          if (order && input === undefined) {
            if (slot[0] !== undefined) overlap()
            const empty = callHost(id, name, null)
            if (empty) {
              slot[2] = undefined
              return empty
            }
          }
        } catch (error) { return Promise.reject(error) }
        return new Promise((resolve, reject) => {
          const call = { id, input: JSON.stringify(input === undefined ? null : input), tool: name }
          if (order && input === undefined) call.omitted = true
          overlap()
          pending.push(call)
          if (order) order.push('c')
          waiters.set(id, { call, promise: undefined, reject, resolve })
        })
      }
      // Reads of one name share its action handler and still return distinct functions.
      if (name !== named) actions = name.includes('.') ? undefined : {
        get(_, action) {
          if (typeof action !== 'string' || action === 'then' || action.includes('.')) return
          if (cell?.sync.includes(name)) return (input) => {
            const host = g.__zembedHost
            if (typeof host !== 'function')
              throw new TypeError(`${name}.${action} is synchronous and needs the web or node library`)
            if (holds(input))
              throw new TypeError(`${name}.${action} is synchronous and cannot wait for a promise in its input`)
            const reply = host('tool', [name, action, input === undefined ? null : input])
            if (reply === null || typeof reply !== 'object') throw new Error('Tool failed')
            if (!('value' in reply)) throw new Error(typeof reply.message === 'string' ? reply.message : 'Tool failed')
            return reply.value
          }
          const call = slot[8][name + '.' + action]
          if (name === 'js' && action === 'exec') return (source, options = {}) => {
            if (typeof source !== 'string' || !options || typeof options !== 'object' ||
                Array.isArray(options) || 'source' in options) throw new TypeError('Invalid js.exec')
            // Each handle crosses the JSON wire as the base64 a cell's init holds.
            const bytes = options.bytes && Object.fromEntries(Object.entries(options.bytes).map(([k, v]) => {
              if (v instanceof Uint8Array) return [k, v.toBase64()]
              throw new TypeError('js.exec bytes must be Uint8Arrays')
            }))
            return call({ ...options, bytes, source })
          }
          if (name === 'py' && action === 'exec') return (source, options) => call({ ...options, source })
          if (name !== 'fs') return call
          // A promise argument settles before the wrapper shapes the input around it.
          const shaped = (path, value, options) => {
            const object = path !== null && typeof path === 'object'
            if (object && value === undefined) return call(path)
            switch (action) {
              case 'writeText': return call(object ? { file: path, text: value } : { path, text: value })
              case 'edit': return call({ file: path, ...value })
              case 'readFile':
                return call({ path, encoding: value }).then(data =>
                  Array.isArray(data) ? new Uint8Array(data) : data)
              case 'writeFile':
              case 'appendFile': {
                const data = value instanceof Uint8Array ? Array.from(value) : value
                return call({ path, data, ...options })
              }
              case 'symlink': return call({ path: value, target: path })
            }
            const [a, b] = ({ __proto__: null, chmod: 'mode', chown: 'uid gid', copyFile: 'dest',
              cp: 'dest', link: 'dest', lutimes: 'atime mtime', rename: 'dest', truncate: 'length',
              utimes: 'atime mtime',
            }[action] ?? '').split(' ')
            return call(a ? { path, [a]: value, ...(b ? { [b]: options } : options) } : { path, ...value })
          }
          return (path, value, options) =>
            path instanceof Promise || value instanceof Promise || options instanceof Promise
              ? Promise.all([path, value, options]).then((a) => shaped(a[0], a[1], a[2]))
              : shaped(path, value, options)
        },
      }
      named = name
      const tool = actions ? new Proxy(invoke, actions) : invoke
      slot[9] = name
      slot[10] = tool
      return tool
    },
  })
  slot[8] = g.tools
  g.ALL_TOOLS = []
  g.text = (value) => emit({ text: stringify(value), type: 'text' })
  g.image = image
  g.audio = audio
  g.generatedImage = generatedImage
  g.content = content
  // Codex sends a notice to the model at once. The cell reports it as an event in order.
  g.notify = (value) => {
    const text = stringify(value)
    if (text.trim() === '') throw new TypeError('notify expects non-empty text')
    slot[5] = true
    if (order) { overlap(); order.push('n') }
    notices.push(text)
  }
  g.console = Object.freeze({
    debug: log('debug'),
    error: log('error'),
    info: log('info'),
    log: log('log'),
    warn: log('warn'),
  })
  const own = new Map()
  g.store = (key, value) => {
    if (typeof key === 'symbol') throw new TypeError('store key must be a string')
    key = String(key)
    const json = JSON.stringify(value)
    if (json === undefined)
      throw new TypeError(`Unable to store ${JSON.stringify(key)}. Only plain serializable objects can be stored.`)
    const size = key.length + json.length
    if (size > left)
      throw new TypeError(`Unable to store ${JSON.stringify(key)}. The session has room for ${left} more bytes of stored values.`)
    left -= size
    values.set(key, json)
    own.set(key, json)
    if (!slot[5] && slot[6] === undefined) {
      slot[6] = key
      slot[7] = json
      return
    }
    if (order) {
      overlap()
      order.push('s')
      writes.push({ key, value: json })
      return
    }
    overlap()
    let entry = slots.get(key)
    if (entry === undefined) {
      entry = { key, value: json }
      writes.push(entry)
      slots.set(key, entry)
    } else entry.value = json
  }
  g.load = (key) => {
    if (typeof key === 'symbol') throw new TypeError('load key must be a string')
    const json = values.get(String(key))
    return json === undefined ? undefined : JSON.parse(json)
  }
  g.setTimeout = (callback, delay) => {
    if (typeof callback !== 'function') throw new TypeError('setTimeout expects a function callback')
    const ms = Number(delay)
    const id = slot[11]++
    const timeout = nextTimeout++
    overlap()
    if (order) order.push('c')
    timeouts.set(timeout, id)
    const entry = { id, input: String(Number.isFinite(ms) && ms > 0 ? Math.trunc(ms) : 0), timer: true, tool: 'setTimeout' }
    waiters.set(id, { call: pending[pending.push(entry) - 1], callback, timeout })
    return timeout
  }
  g.clearTimeout = (timeout) => {
    if (timeout === undefined || timeout === null) return
    const n = Number(timeout)
    if (!Number.isFinite(n) || n <= 0) return
    const id = timeouts.get(Math.trunc(n))
    if (id === undefined) return
    timeouts.delete(Math.trunc(n))
    waiters.delete(id)
    dropped.add(id)
    slot[5] = true
    if (order) { overlap(); order.push('t') }
    cleared.push(id)
  }
  g.yield_control = () => {
    slot[5] = true
    if (order) { overlap(); order.push('y') }
    yielded = true
  }
  g.exit = exit
  return (id, name, link) => {
    const missing = () => {
      const error = new ReferenceError(`could not load module '${id}'`)
      error.stack = ''
      throw error
    }
    if (!link) return (async () => {
      id = String(id)
      if (id === 'zembed') return imports?.() ?? missing()
      if (id === 'zembed:cell') return cell ? module() : missing()
      if (imageImport) return imageImport(id, name)
      return missing()
    })()
    const exports = id === 'zembed' ? imports?.() : id === 'zembed:cell' ? cell && module() : imageImport?.link?.(id)
    if (!exports) return missing()
    if (name === null) return exports
    if (name in exports) return exports[name]
    const error = new SyntaxError(`module '${id}' has no export '${name}'`)
    error.stack = ''
    throw error
  }
}
