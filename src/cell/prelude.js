// The globals a cell sees, run once in each cell's context before the cell's module. A nested
// tool call becomes a promise and a pending call that the host reads with report and settles
// with resolve, so a cell suspends between host round trips with no thread and no callback.
// `context` is JSON from the engine: the session's stored values, the bytes left for more, and
// the deferred tools' `ALL_TOOLS` entries.
(function (g, exit, context) {
  'use strict'
  const pending = []
  const waiters = new Map()
  const output = []
  const { all_tools: allTools = [], room, stored } = JSON.parse(context)
  // Each value as JSON text, so `load` returns a fresh copy, as a structured clone would.
  const values = new Map(stored.map((entry) => [entry.key, entry.value]))
  const writes = new Map()
  let left = room
  let next = 1
  let yielded = false
  // `setTimeout` ids, each with the call id its timer travels as, and the cleared timers' call
  // ids, which the host settles without running anything.
  const timeouts = new Map()
  const cleared = []
  const dropped = new Set()
  let nextTimeout = 1

  const call = (name, input) =>
    new Promise((resolve, reject) => {
      const id = next++
      // The input travels as JSON text, so a host reads it without a JSON value type.
      const entry = { id, input: JSON.stringify(input === undefined ? null : input), tool: name }
      waiters.set(id, { call: pending[pending.push(entry) - 1], reject, resolve })
    })

  // `serialize_output_text`: primitives print as String does, anything else as JSON when it
  // has a JSON form.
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

  // `normalize_output_image`: a data URL, from a string, `{ image_url, detail }`, or an MCP
  // image block, with its detail, `high` by default.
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
    output.push({ detail, image_url: url, type: 'image' })
  }

  Object.defineProperty(g, '__zc', {
    value: Object.freeze({
      report() {
        const report = { calls: pending.splice(0), output: output.splice(0) }
        if (cleared.length > 0) report.cleared = cleared.splice(0)
        if (writes.size > 0) {
          report.stores = [...writes].map(([key, value]) => ({ key, value }))
          writes.clear()
        }
        if (yielded) report.yield = true
        yielded = false
        return JSON.stringify(report)
      },
      resolve(id, value, failed) {
        if (dropped.delete(id)) return true
        const waiter = waiters.get(id)
        if (waiter === undefined) return false
        waiters.delete(id)
        // A timer's callback runs now, and a throw from it fails the cell.
        if (waiter.timeout !== undefined) {
          timeouts.delete(waiter.timeout)
          waiter.callback()
        } else if (failed) waiter.reject(new Error(stringify(value)))
        else waiter.resolve(value)
        return true
      },
      // Every call the cell still waits on and every value it stored, as reports list them,
      // for a host that thawed the cell from a snapshot and lost the reports before it.
      waiting() {
        const stores = [...own].map(([key, value]) => ({ key, value }))
        return JSON.stringify({ calls: [...waiters.values()].map((w) => w.call), output: [], stores })
      },
    }),
  })

  g.tools = new Proxy(
    {},
    {
      get(_, name) {
        if (typeof name !== 'string') return undefined
        return (input) => call(name, input)
      },
    },
  )
  // Codex lists the tools left out of `exec`'s description here, each `{ name, description }`.
  g.ALL_TOOLS = allTools
  g.text = (value) => {
    output.push({ text: stringify(value), type: 'text' })
  }
  g.image = image
  // Each value the cell stored, which a thaw reports again: the host applies a cell's writes
  // when it ends, and the host that read the earlier reports is gone.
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
    writes.set(key, json)
    own.set(key, json)
  }
  g.load = (key) => {
    if (typeof key === 'symbol') throw new TypeError('load key must be a string')
    const json = values.get(String(key))
    return json === undefined ? undefined : JSON.parse(json)
  }
  // `setTimeout`: the delay is a whole number of milliseconds, 0 when it is not a positive
  // finite number. A pending timer does not keep the cell alive.
  g.setTimeout = (callback, delay) => {
    if (typeof callback !== 'function') throw new TypeError('setTimeout expects a function callback')
    const ms = Number(delay)
    const id = next++
    const timeout = nextTimeout++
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
    cleared.push(id)
  }
  g.yield_control = () => {
    yielded = true
  }
  g.exit = exit
})(globalThis, __zc_exit, __zc_context)
