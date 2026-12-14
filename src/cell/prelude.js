// Cell globals. See cell.zig for the host protocol.
globalThis.__zc_boot = function (g, exit, slot, callHost, settle) {
  'use strict'
  let pending = []
  const waiters = new Map()
  slot[12] = waiters
  let output = []
  // Each load returns a fresh copy.
  const values = new Map()
  let writes = []
  const slots = new Map()
  let left
  let order
  slot[11] = (context) => {
    const data = JSON.parse(context)
    if (data.ordered) {
      order = []
      g.sandbox = new Proxy({}, {
        get(_, program) {
          if (typeof program !== 'string' || program === 'then' || program.includes('.')) return
          return new Proxy({}, {
            get(_, action) {
              if (typeof action !== 'string' || action === 'then' || action.includes('.')) return
              return slot[8][program + '.' + action]
            },
          })
        },
      })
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

  // Slot: id, tool, serialized input, promise, reported, mixed batch, store key and value,
  // tools proxy, last method name and closure, and next call id.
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

  g.tools = new Proxy(
    {},
    {
      get(_, name) {
        if (typeof name !== 'string' || (order && name === 'then')) return undefined
        const invoke = (input) => {
          const id = slot[11]++
          try {
            // run.zig charges five fuel units for this success path.
            const promise = callHost(id, name, input)
            if (promise) return promise
            if (order && input === undefined) {
              const empty = callHost(id, name, null)
              if (empty) {
                // An empty input slot distinguishes omission from serialized null.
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
        slot[9] = name
        slot[10] = invoke
        return invoke
      },
    },
  )
  slot[8] = g.tools
  // Reserve the global in enumeration order, even when the host supplies no tools.
  g.ALL_TOOLS = []
  g.text = (value) => {
    slot[5] = true
    const text = stringify(value)
    if (order) { overlap(); order.push('o') }
    output.push({ text, type: 'text' })
  }
  g.image = image
  // A thaw replays all writes.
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
}
