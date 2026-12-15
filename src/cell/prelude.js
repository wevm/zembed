globalThis.__zc_boot = function (g, exit, slot, callHost, settle, imageImport) {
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
  // Sandbox cells fill these once. Manual cells leave them unset and import nothing.
  let imports
  let namespace
  // The `zembed:cell` module and the messages since the last report. One binding keeps prelude
  // boot to the allocations it had before the module existed.
  let cell
  slot[11] = (context) => {
    const data = JSON.parse(context)
    if (data.ordered) {
      // The host attaches context to this cell only. Children and other cells never see it.
      // Freeze the parsed tree with an explicit stack. It holds only plain objects and arrays.
      const stack = [data.context]
      while (stack.length > 0) {
        const value = stack.pop()
        if (value === null || typeof value !== 'object' || Object.isFrozen(value)) continue
        Object.freeze(value)
        for (const key of Object.keys(value)) stack.push(value[key])
      }
      const module = Object.create(null)
      // Synchronous tools answer through the host bridge, so their actions return values.
      cell = { messages: undefined, module, sync: data.sync ?? [] }
      module.context = data.context
      module.emit = (name, value) => {
        if (typeof name !== 'string' || name === '') throw new TypeError('emit expects a non-empty message name')
        const json = JSON.stringify(value === undefined ? null : value)
        if (json === undefined)
          throw new TypeError(`Unable to emit ${JSON.stringify(name)}. Only plain serializable values can be sent.`)
        slot[5] = true
        overlap()
        order.push('m')
        ;(cell.messages ??= []).push({ data: json, name })
      }
      // Each handle holds base64 until its single take. A snapshot after the take omits it.
      const handles = Object.assign(Object.create(null), data.bytes)
      const decode = Uint8Array.fromBase64
      module.bytes = Object.freeze({
        take(name) {
          if (typeof name !== 'string' || !(name in handles))
            throw new TypeError(`No bytes named ${JSON.stringify(String(name))}. Each handle can be taken once.`)
          const text = handles[name]
          delete handles[name]
          return decode(text)
        },
      })
      Object.defineProperty(module, Symbol.toStringTag, { value: 'Module' })
      Object.freeze(module)
      order = []
      let active
      let selected
      imports = () => {
        if (slot[13] === undefined) return namespace
        if (active !== slot[13]) {
          active = slot[13]
          const view = Object.create(null)
          for (const name of JSON.parse(active)) if (namespace[name]) view[name] = namespace[name]
          Object.defineProperty(view, Symbol.toStringTag, { value: 'Module' })
          selected = Object.freeze(view)
        }
        return selected
      }
      namespace = Object.create(null)
      for (const name of data.grants ?? []) namespace[name] = g.tools[name]
      Object.defineProperty(namespace, Symbol.toStringTag, { value: 'Module' })
      Object.freeze(namespace)
    }
    if (data.all_tools !== undefined) g.ALL_TOOLS = data.all_tools
    left = data.room
    for (const entry of data.stored) values.set(entry.key, entry.value)
    slot[11] = 1
  }
  let yielded = false
  const timeouts = new Map()
  const cleared = []
  const dropped = new Set()
  let nextTimeout = 1

  const overlap = () => {
    slot[5] = true
    if (slot[0] !== undefined) {
      const call = { id: slot[0], input: slot[2] ?? 'null', tool: slot[1] }
      if (slot[2] === undefined) call.omitted = true
      if (!slot[4]) {
        pending.push(call)
        if (order) order.push('c')
      }
      waiters.set(call.id, { call, promise: slot[3] })
      slot[0] = slot[3] = undefined
    }
    if (slot[6] !== undefined) {
      const entry = { key: slot[6], value: slot[7] }
      writes.push(entry)
      if (order) order.push('s')
      slots.set(entry.key, entry)
      slot[6] = undefined
    }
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
        if (typeof value.type !== 'string') throw new TypeError(imageExpects)
        if (value.type !== 'image') throw new TypeError(`image only accepts MCP image blocks, got "${value.type}"`)
        if (typeof value.data !== 'string' || value.data === '') throw new TypeError('image expected MCP image data')
        const mime = [value.mimeType, value.mime_type].find((m) => typeof m === 'string' && m !== '')
        url = value.data.slice(0, 5).toLowerCase() === 'data:' ? value.data : `data:${mime ?? 'application/octet-stream'};base64,${value.data}`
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
    slot[5] = true
    if (order) { overlap(); order.push('o') }
    output.push({ detail, image_url: url, type: 'image' })
  }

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
        if (yielded) report.yield = true
        yielded = false
        if (order) {
          report.order = order.join('')
          order = []
        }
        slot[5] = false
        return JSON.stringify(report)
      },
      resolve(id, value, failed) {
        if (slot[0] === id) overlap()
        if (dropped.delete(id)) return true
        const waiter = waiters.get(id)
        if (waiter === undefined) return false
        waiters.delete(id)
        if (waiter.timeout !== undefined) {
          timeouts.delete(waiter.timeout)
          waiter.callback()
        } else if (waiter.promise) settle(waiter.promise, failed ? new Error(stringify(value)) : value, failed)
        else if (failed) waiter.reject(new Error(stringify(value)))
        else waiter.resolve(value)
        return true
      },
      waiting() {
        overlap()
        const stores = [...own].map(([key, value]) => ({ key, value }))
        return JSON.stringify({ calls: [...waiters.values()].map((w) => w.call), output: [], stores })
      },
    }),
  })

  // The action handler of the last tool name read. Each new name replaces it.
  let named
  let actions
  // `tools` and `sandbox` name one object. A tool is callable for a flat name, as in
  // `tools.exec_command(input)`, and its properties call actions, as in `sandbox.fs.readFile(path)`.
  g.tools = g.sandbox = new Proxy({}, {
    get(_, name) {
      if (typeof name !== 'string' || (order && name === 'then')) return undefined
      if (namespace?.[name]) return namespace[name]
      const invoke = (input) => {
        const id = slot[11]++
        try {
          const promise = callHost(id, name, input)
          if (promise) return promise
          if (order && input === undefined) {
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
            const reply = host('tool', [name, action, input === undefined ? null : input])
            if (reply === null || typeof reply !== 'object' || !('value' in reply)) throw new Error('Tool failed')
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
          if (name !== 'fs') return call
          return (path, value, options) => {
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
              case 'copyFile':
              case 'cp':
              case 'rename': return call({ path, dest: value, ...options })
              case 'truncate': return call({ path, length: value })
              default: return call({ path, ...value })
            }
          }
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
  g.text = (value) => {
    slot[5] = true
    const text = stringify(value)
    if (order) { overlap(); order.push('o') }
    output.push({ text, type: 'text' })
  }
  g.image = image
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
      if (id === 'zembed:cell') return cell?.module ?? missing()
      if (imageImport) return imageImport(id, name)
      return missing()
    })()
    const exports = id === 'zembed' ? imports?.() : id === 'zembed:cell' ? cell?.module : imageImport?.link?.(id)
    if (!exports) return missing()
    if (name === null) return exports
    if (name in exports) return exports[name]
    const error = new SyntaxError(`module '${id}' has no export '${name}'`)
    error.stack = ''
    throw error
  }
}
