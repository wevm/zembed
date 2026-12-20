// Reads the static tables of a generated Rust source: each `static NAME: TYPE = VALUE;` becomes
// NAME's value as JavaScript data. Strings decode their escapes, arrays and tuples become arrays,
// a struct literal becomes an object, `&NAME` resolves to that static, and `None` becomes null.
import * as fs from 'node:fs'

export function read(path) {
  const src = fs.readFileSync(path, 'utf8')
  const statics = {}
  const re = /^(?:pub(?:\([a-z:]+\))? )?(?:static|const) ([A-Z0-9_]+): [^=]+= /gm
  let m
  while ((m = re.exec(src))) {
    const p = { s: src, i: re.lastIndex }
    statics[m[1]] = value(p)
    re.lastIndex = p.i
  }
  const resolve = (v) => {
    if (v && v.ref !== undefined) return resolve(statics[v.ref])
    if (Array.isArray(v)) return v.map(resolve)
    if (v && typeof v === 'object') {
      for (const k of Object.keys(v)) v[k] = resolve(v[k])
    }
    return v
  }
  for (const k of Object.keys(statics)) statics[k] = resolve(statics[k])
  return statics
}

function skip(p) {
  for (;;) {
    while (/\s/.test(p.s[p.i])) p.i++
    if (p.s.startsWith('//', p.i)) {
      while (p.s[p.i] !== '\n') p.i++
      continue
    }
    return
  }
}

function list(p, close) {
  const out = []
  for (;;) {
    skip(p)
    if (p.s[p.i] === close) {
      p.i++
      return out
    }
    out.push(value(p))
    skip(p)
    if (p.s[p.i] === ',') p.i++
  }
}

function value(p) {
  skip(p)
  const c = p.s[p.i]
  if (c === '&') {
    p.i++
    return value(p)
  }
  if (c === '[') {
    p.i++
    return list(p, ']')
  }
  if (c === '(') {
    p.i++
    return list(p, ')')
  }
  if (c === '"') return string(p)
  if (c === '-' || /[0-9]/.test(c)) {
    const m = /^-?[0-9_]+(\.[0-9]+)?([a-z][a-z0-9]*)?/.exec(p.s.slice(p.i, p.i + 40))
    p.i += m[0].length
    return Number(m[0].replace(/_/g, '').replace(/[a-z][a-z0-9]*$/, ''))
  }
  const m = /^[A-Za-z_][A-Za-z0-9_:]*/.exec(p.s.slice(p.i, p.i + 80))
  p.i += m[0].length
  const name = m[0]
  skip(p)
  if (name === 'None') return null
  if (name === 'true' || name === 'false') return name === 'true'
  if (p.s[p.i] === '(') {
    p.i++
    const args = list(p, ')')
    return args.length === 1 ? args[0] : args
  }
  if (p.s[p.i] === '{') {
    p.i++
    const o = {}
    for (;;) {
      skip(p)
      if (p.s[p.i] === '}') {
        p.i++
        return o
      }
      const k = /^[a-z_0-9]+/.exec(p.s.slice(p.i, p.i + 40))[0]
      p.i += k.length
      skip(p)
      p.i++
      o[k] = value(p)
      skip(p)
      if (p.s[p.i] === ',') p.i++
    }
  }
  return { ref: name }
}

function string(p) {
  let out = ''
  p.i++
  for (;;) {
    const c = p.s[p.i++]
    if (c === '"') return out
    if (c !== '\\') {
      out += c
      continue
    }
    const e = p.s[p.i++]
    if (e === 'u') {
      const end = p.s.indexOf('}', p.i)
      out += String.fromCodePoint(parseInt(p.s.slice(p.i + 1, end), 16))
      p.i = end + 1
    } else if (e === 'n') out += '\n'
    else if (e === 't') out += '\t'
    else if (e === '0') out += '\0'
    else if (e === 'x') {
      out += String.fromCharCode(parseInt(p.s.slice(p.i, p.i + 2), 16))
      p.i += 2
    } else if (e === '\n') {
      while (/\s/.test(p.s[p.i])) p.i++
    } else out += e
  }
}
