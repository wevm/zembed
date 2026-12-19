// Builtins that call functions, written in JavaScript so no native calls back into the
// interpreter (src/builtins.zig). This script runs once per realm, before any cell code,
// with `__intrinsics`, which it removes from the global object. Each method follows its
// ECMA-262 algorithm for the arrays, strings, and collections the engine serves.
(function bootstrap(g, I) {
  'use strict'
  const child = g === undefined
  if (child) {
    g = globalThis
    I = g.__intrinsics
    delete g.__intrinsics
  }
  // The realm's own constructors, bound once, so a cell that replaces a global such as
  // `globalThis.Object` changes no builtin's result and runs none of its code.
  const {
    AggregateError, Array, ArrayBuffer, AsyncDisposableStack, BigInt, Boolean, DataView, Date,
    DisposableStack, Error, Function, Int8Array, Iterator, JSON, Map, Math, Number, Object,
    Promise, Proxy, RangeError, ReferenceError, RegExp, Set, String, SuppressedError, Symbol,
    SyntaxError, TypeError, Uint8Array, WeakMap, WeakSet,
  } = g
  const define = (target, methods) => {
    for (const key of Object.keys(methods)) {
      Object.defineProperty(target, key, { value: methods[key], writable: true, configurable: true })
    }
  }
  const callable = (f) => {
    if (typeof f !== 'function' && !htmlDda(f)) throw new TypeError('not a function')
  }
  const htmlDda = v => typeof v === 'undefined' && v !== undefined
  define(Number, { parseFloat, parseInt })
  const arrayIs = Array.isArray
  const A = Array.prototype
  const objectString = Object.prototype.toString
  const unscopables = Object.create(null)
  for (const key of ['at', 'copyWithin', 'entries', 'fill', 'find', 'findIndex', 'findLast',
    'findLastIndex', 'flat', 'flatMap', 'includes', 'keys', 'toReversed', 'toSorted',
    'toSpliced', 'values']) unscopables[key] = true
  Object.defineProperty(A, Symbol.unscopables, { value: unscopables, configurable: true })
  const NativeMap = Map
  const NativeSet = Set
  const NativeAggregateError = AggregateError

  // The iteration methods of ECMA-262 23.1.3 for any object: each converts `this` with
  // ToObject, reads its length once, and only then checks the callback.
  define(A, {
    map(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      const out = speciesArray(o, n)
      for (let i = 0; i < n; i++) if (i in o) createData(out, i, f.call(self, o[i], i, o))
      return out
    },
    filter(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      const out = speciesArray(o, 0)
      let to = 0
      for (let i = 0; i < n; i++) {
        if (!(i in o)) continue
        const v = o[i]
        if (f.call(self, v, i, o)) createData(out, to++, v)
      }
      return out
    },
    forEach(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = 0; i < n; i++) if (i in o) f.call(self, o[i], i, o)
    },
    some(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = 0; i < n; i++) if (i in o && f.call(self, o[i], i, o)) return true
      return false
    },
    every(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = 0; i < n; i++) if (i in o && !f.call(self, o[i], i, o)) return false
      return true
    },
    find(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = 0; i < n; i++) {
        const v = o[i]
        if (f.call(self, v, i, o)) return v
      }
      return undefined
    },
    findIndex(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = 0; i < n; i++) if (f.call(self, o[i], i, o)) return i
      return -1
    },
    findLast(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = n - 1; i >= 0; i--) {
        const v = o[i]
        if (f.call(self, v, i, o)) return v
      }
      return undefined
    },
    findLastIndex(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      for (let i = n - 1; i >= 0; i--) if (f.call(self, o[i], i, o)) return i
      return -1
    },
    reduce(f, ...init) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      let i = 0
      let acc = init.length > 0 ? init[0] : undefined
      // Without an initial value, the first element present starts the sum.
      if (init.length === 0) {
        while (i < n && !(i in o)) i++
        if (i >= n) throw new TypeError('empty array')
        acc = o[i++]
      }
      for (; i < n; i++) if (i in o) acc = f(acc, o[i], i, o)
      return acc
    },
    reduceRight(f, ...init) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      let i = n - 1
      let acc = init.length > 0 ? init[0] : undefined
      if (init.length === 0) {
        while (i >= 0 && !(i in o)) i--
        if (i < 0) throw new TypeError('empty array')
        acc = o[i--]
      }
      for (; i >= 0; i--) if (i in o) acc = f(acc, o[i], i, o)
      return acc
    },
    flatMap(f, self = undefined) {
      const o = toObj(this)
      const n = lengthOf(o)
      callable(f)
      const out = speciesArray(o, 0)
      let to = 0
      // FlattenIntoArray with depth 1: each result's elements, holes left out.
      for (let i = 0; i < n; i++) {
        if (!(i in o)) continue
        const v = f.call(self, o[i], i, o)
        if (!arrayIs(v)) {
          growTo(to + 1)
          createData(out, to++, v)
          continue
        }
        for (let k = 0, m = lengthOf(v); k < m; k++) {
          if (!(k in v)) continue
          growTo(to + 1)
          createData(out, to++, v[k])
        }
      }
      return out
    },
    sort(f) {
      if (f !== undefined) callable(f)
      const o = toObj(this)
      const len = lengthOf(o)
      const items = sortedItems(o, len, f, true)
      for (let i = 0; i < items.length; i++) o[i] = items[i]
      for (let i = items.length; i < len; i++) delete o[i]
      return o
    },
    toSorted(f) {
      if (f !== undefined) callable(f)
      const o = toObj(this)
      const len = lengthOf(o)
      const out = new Array(arrayLength(len))
      const items = sortedItems(o, len, f, false)
      for (let i = 0; i < len; i++) createData(out, i, items[i])
      return out
    },
    toReversed() {
      const o = toObj(this)
      const len = lengthOf(o)
      const out = new Array(arrayLength(len))
      for (let i = 0; i < len; i++) createData(out, i, o[len - 1 - i])
      return out
    },
  })
  // ArrayCreate's bound on a new array's length (ECMA-262 10.4.2.2).
  const arrayLength = (len) => {
    if (len > 2 ** 32 - 1) throw new RangeError('invalid array length')
    return len
  }
  // SortIndexedProperties (ECMA-262 23.1.3.30.1): the values sorted with undefined last. With
  // `skipHoles`, holes stay out and `sort` deletes their indices; without, they read as
  // undefined, as `toSorted` needs.
  const sortedItems = (o, len, f, skipHoles) => {
    const items = []
    // A dense array's elements are room it already holds, so the copy takes it at once.
    I.reserve(items, o)
    let undefs = 0
    for (let i = 0; i < len; i++) {
      if (skipHoles && !(i in o)) continue
      const v = o[i]
      if (v === undefined) undefs++
      else createData(items, items.length, v)
    }
    const cmp =
      f === undefined
        ? (a, b) => {
            const x = toStr(a)
            const y = toStr(b)
            return x < y ? -1 : x > y ? 1 : 0
          }
        : f
    const sorted = mergeSort(items, cmp)
    for (let i = 0; i < undefs; i++) createData(sorted, sorted.length, undefined)
    return sorted
  }

  // A stable bottom-up merge sort. `sortStep` merges natively and stops at each comparison,
  // whose operands it leaves in slots 0 and 1. This loop calls `cmp` and applies ToNumber to
  // the result (SortCompare, ECMA-262 23.1.3.30.2), and ends with the state array holding the
  // sorted items.
  const sortStart = I.sortStart
  const sortStep = I.sortStep
  const mergeSort = (items, cmp) => {
    const st = sortStart(items)
    let r = 0
    while (sortStep(st, r)) {
      const x = cmp(st[0], st[1])
      r = typeof x === 'number' ? x : +x
    }
    return st
  }


  const forEachEntry = (entries) => ({
    forEach(f, self = undefined) {
      const it = applyIntrinsic(entries, this, [])
      callable(f)
      for (const pair of it) applyIntrinsic(f, self, [pair[1], pair[0], this])
    },
  }).forEach

  for (const C of [Map, Set]) {
    define(C.prototype, { forEach: forEachEntry(C.prototype.entries) })
    Object.defineProperty(C, Symbol.species, {
      get: Object.getOwnPropertyDescriptor({ get [Symbol.species]() { return this } }, Symbol.species).get,
      configurable: true,
    })
  }

  const getDescriptor = Object.getOwnPropertyDescriptor
  const defineProp = Object.defineProperty
  const ownKeys = (o) => {
    const keys = Object.getOwnPropertyNames(o)
    for (const k of Object.getOwnPropertySymbols(o)) createData(keys, keys.length, k)
    return keys
  }
  const requireTarget = (o) => {
    if (o === null || (typeof o !== 'object' && typeof o !== 'function')) {
      throw new TypeError('not an object')
    }
  }
  define(Object, {
    defineProperties(o, props) {
      requireTarget(o)
      props = toObj(props)
      for (const k of rOwnKeys(props)) {
        const d = getDescriptor(props, k)
        if (d !== undefined && d.enumerable) defineProp(o, k, props[k])
      }
      return o
    },
    getOwnPropertyDescriptors(o) {
      const out = {}
      o = toObj(o)
      for (const k of rOwnKeys(o)) {
        const d = getDescriptor(o, k)
        // A key such as `__proto__` becomes an own property, not a call of its setter.
        if (d !== undefined) defineProp(out, k, { value: d, writable: true, enumerable: true, configurable: true })
      }
      return out
    },
    groupBy(items, f) {
      callable(f)
      const out = Object.create(null)
      let i = 0
      for (const v of items) {
        const k = keyOf(f(v, i++))
        if (Object.hasOwn(out, k)) out[k].push(v)
        else out[k] = [v]
      }
      return out
    },
  })
  define(Map, {
    groupBy(items, f) {
      callable(f)
      const out = new NativeMap()
      let i = 0
      for (const v of items) {
        const k = f(v, i++)
        const list = out.get(k)
        if (list === undefined) out.set(k, [v])
        else list.push(v)
      }
      return out
    },
  })
  define(Object.prototype, {
    toLocaleString() {
      return this.toString()
    },
  })
  const nativeApply = Function.prototype.apply
  const nativeBind = Function.prototype.bind
  const applyIntrinsic = Function.prototype.call.bind(nativeApply)
  const argumentList = (args) => {
    requireTarget(args)
    const n = lengthOf(args)
    const list = new Array(n)
    for (let i = 0; i < n; i++) createData(list, i, args[i])
    return list
  }
  define(Function.prototype, {
    bind(self, ...args) {
      callable(this)
      const proto = rProto(this)
      const bound = nativeBind.call(this, self, ...args)
      Object.setPrototypeOf(bound, proto)
      const len = nativeHasOwn(this, 'length') ? this.length : 0
      const length = typeof len === 'number' ? Math.max(0, toInteger(len) - args.length) : 0
      defineProp(bound, 'length', { value: length })
      const name = this.name
      defineProp(bound, 'name', { value: 'bound ' + (typeof name === 'string' ? name : '') })
      return bound
    },
  })

  // Proxy exotic objects (ECMA-262 10.5). Each internal method dispatches to its trap.
  // A handler may run JavaScript, so the interpreter invokes these methods in a frame.
  // `proxyParts` returns [target, handler] and throws once the proxy is revoked. A `strict`
  // operation throws where the reflective one returns false.
  const proxyParts = I.proxyParts
  const isProxy = I.isProxy
  const isConstructor = I.isConstructor
  const chainHasProxy = I.chainHasProxy
  const nativeHasOwn = Object.hasOwn
  const nativeGetProto = Object.getPrototypeOf
  // The internal methods of any object, without the stack frame a `Reflect` method adds.
  const rOwnKeys = (o) => (isProxy(o) ? proxyOwnKeys(o) : ownKeys(o))
  const rDesc = (o, k) => (isProxy(o) ? proxyGetOwnProperty(o, k) : getDescriptor(o, k))
  const rProto = (o) => (isProxy(o) ? proxyGetPrototypeOf(o) : nativeGetProto(o))
  const rIsExt = (o) => (isProxy(o) ? proxyIsExtensible(o) : Object.isExtensible(o))
  const isObj = (v) => v !== null && (typeof v === 'object' || typeof v === 'function' || htmlDda(v))
  const trapOf = (handler, name) => {
    const t = handler[name]
    return t === null ? undefined : t
  }
  const callTrap = (trap, handler, args) => nativeApply.call(trap, handler, args)
  const keyOf = (k) => {
    if (isObj(k)) k = primitive(k, 'string')
    return typeof k === 'symbol' ? k : nativeString(k)
  }
  const isAccessor = (d) => d !== undefined && ('get' in d || 'set' in d)
  const isData = (d) => d !== undefined && ('value' in d || 'writable' in d)
  // ToPropertyDescriptor (ECMA-262 6.2.6.5): a fresh record with only the fields `o` has.
  const toDescriptor = (o) => {
    if (!isObj(o)) throw new TypeError('not an object')
    const d = {}
    if ('enumerable' in o) d.enumerable = !!o.enumerable
    if ('configurable' in o) d.configurable = !!o.configurable
    if ('value' in o) d.value = o.value
    if ('writable' in o) d.writable = !!o.writable
    if ('get' in o) {
      const f = o.get
      if (f !== undefined && typeof f !== 'function') throw new TypeError('invalid getter')
      d.get = f
    }
    if ('set' in o) {
      const f = o.set
      if (f !== undefined && typeof f !== 'function') throw new TypeError('invalid setter')
      d.set = f
    }
    if (('get' in d || 'set' in d) && ('value' in d || 'writable' in d)) {
      throw new TypeError('cannot have setter/getter and value or writable')
    }
    return d
  }
  // CompletePropertyDescriptor (ECMA-262 6.2.6.6).
  const completeDescriptor = (d) => {
    if (isAccessor(d)) {
      if (!('get' in d)) d.get = undefined
      if (!('set' in d)) d.set = undefined
    } else {
      if (!('value' in d)) d.value = undefined
      if (!('writable' in d)) d.writable = false
    }
    if (!('enumerable' in d)) d.enumerable = false
    if (!('configurable' in d)) d.configurable = false
    return d
  }
  // IsCompatiblePropertyDescriptor (ECMA-262 10.1.6.2) without the object to change.
  const compatible = (extensible, d, current) => {
    if (current === undefined) return extensible
    if (current.configurable) return true
    if (d.configurable) return false
    if ('enumerable' in d && d.enumerable !== current.enumerable) return false
    const generic = !isAccessor(d) && !isData(d)
    if (!generic && isAccessor(d) !== isAccessor(current)) return false
    if (isAccessor(current)) {
      if ('get' in d && d.get !== current.get) return false
      if ('set' in d && d.set !== current.set) return false
    } else if (!current.writable) {
      if (d.writable) return false
      if ('value' in d && !Object.is(d.value, current.value)) return false
    }
    return true
  }
  const proxyGetPrototypeOf = (p) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'getPrototypeOf')
    if (trap === undefined) return rProto(t)
    const v = callTrap(trap, h, [t])
    if (v !== null && !isObj(v)) throw new TypeError('proxy: inconsistent prototype')
    if (!rIsExt(t) && v !== rProto(t)) {
      throw new TypeError('proxy: inconsistent prototype')
    }
    return v
  }
  const proxySetPrototypeOf = (p, v, strict) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'setPrototypeOf')
    if (trap === undefined) {
      if (!strict) return Reflect.setPrototypeOf(t, v)
      Object.setPrototypeOf(t, v)
      return true
    }
    if (!callTrap(trap, h, [t, v])) {
      if (strict) throw new TypeError('proxy: bad prototype')
      return false
    }
    if (!rIsExt(t) && v !== rProto(t)) {
      throw new TypeError('proxy: inconsistent prototype')
    }
    return true
  }
  const proxyIsExtensible = (p) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'isExtensible')
    if (trap === undefined) return rIsExt(t)
    const r = !!callTrap(trap, h, [t])
    if (r !== rIsExt(t)) throw new TypeError('proxy: inconsistent isExtensible')
    return r
  }
  const proxyPreventExtensions = (p, strict) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'preventExtensions')
    if (trap === undefined) {
      if (!strict) return Reflect.preventExtensions(t)
      Object.preventExtensions(t)
      return true
    }
    const r = !!callTrap(trap, h, [t])
    if (r && rIsExt(t)) throw new TypeError('proxy: inconsistent preventExtensions')
    if (!r && strict) throw new TypeError('proxy: inconsistent preventExtensions')
    return r
  }
  const proxyGetOwnProperty = (p, k) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'getOwnPropertyDescriptor')
    if (trap === undefined) return rDesc(t, k)
    const r = callTrap(trap, h, [t, k])
    const fail = 'proxy: inconsistent getOwnPropertyDescriptor'
    if (r !== undefined && !isObj(r)) throw new TypeError(fail)
    const td = rDesc(t, k)
    if (r === undefined) {
      if (td === undefined) return undefined
      if (!td.configurable || !rIsExt(t)) throw new TypeError(fail)
      return undefined
    }
    const extensible = rIsExt(t)
    const d = completeDescriptor(toDescriptor(r))
    if (!compatible(extensible, d, td)) throw new TypeError(fail)
    if (!d.configurable) {
      if (td === undefined || td.configurable) throw new TypeError(fail)
      if ('writable' in d && !d.writable && td.writable) throw new TypeError(fail)
    }
    return d
  }
  const proxyDefineProperty = (p, k, d, strict) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'defineProperty')
    if (trap === undefined) {
      if (!strict) return Reflect.defineProperty(t, k, d)
      defineProp(t, k, d)
      return true
    }
    const descriptor = {}
    for (const field of ['value', 'writable', 'get', 'set', 'enumerable', 'configurable']) {
      if (Object.hasOwn(d, field)) createData(descriptor, field, d[field])
    }
    if (!callTrap(trap, h, [t, k, descriptor])) {
      if (strict) throw new TypeError('proxy: defineProperty exception')
      return false
    }
    const td = rDesc(t, k)
    const extensible = rIsExt(t)
    const notConfigurable = 'configurable' in d && !d.configurable
    const fail = 'proxy: inconsistent defineProperty'
    if (td === undefined) {
      if (!extensible || notConfigurable) throw new TypeError(fail)
    } else {
      if (!compatible(extensible, d, td) || (notConfigurable && td.configurable)) {
        throw new TypeError(fail)
      }
      if (isData(td) && !td.configurable && td.writable && 'writable' in d && !d.writable) {
        throw new TypeError(fail)
      }
    }
    return true
  }
  const proxyHas = (p, k) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'has')
    if (trap === undefined) return Reflect.has(t, k)
    const r = !!callTrap(trap, h, [t, k])
    if (!r) {
      const td = rDesc(t, k)
      if (td !== undefined && (!td.configurable || !rIsExt(t))) {
        throw new TypeError('proxy: inconsistent has')
      }
    }
    return r
  }
  const proxyGet = (p, k, receiver) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'get')
    if (trap === undefined) return getWith(t, k, receiver)
    const v = callTrap(trap, h, [t, k, receiver])
    const td = rDesc(t, k)
    if (td !== undefined && !td.configurable) {
      const fixed = isData(td) && !td.writable && !Object.is(v, td.value)
      if (fixed || (isAccessor(td) && td.get === undefined && v !== undefined)) {
        throw new TypeError('proxy: inconsistent get')
      }
    }
    return v
  }
  const proxySet = (p, k, v, receiver, strict) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'set')
    if (trap === undefined) return setWith(t, k, v, receiver, strict)
    if (!callTrap(trap, h, [t, k, v, receiver])) {
      if (strict) throw new TypeError('proxy: cannot set property')
      return false
    }
    const td = rDesc(t, k)
    if (td !== undefined && !td.configurable) {
      const fixed = isData(td) && !td.writable && !Object.is(v, td.value)
      if (fixed || (isAccessor(td) && td.set === undefined)) {
        throw new TypeError('proxy: inconsistent set')
      }
    }
    return true
  }
  const proxyDelete = (p, k, strict) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'deleteProperty')
    const r = trap === undefined ? Reflect.deleteProperty(t, k) : !!callTrap(trap, h, [t, k])
    if (r && trap !== undefined) {
      const td = rDesc(t, k)
      if (td !== undefined && (!td.configurable || !rIsExt(t))) {
        throw new TypeError('proxy: inconsistent deleteProperty')
      }
    }
    if (!r && strict) throw new TypeError('could not delete property')
    return r
  }
  const proxyOwnKeys = (p) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'ownKeys')
    if (trap === undefined) return rOwnKeys(t)
    const list = callTrap(trap, h, [t])
    if (!isObj(list)) throw new TypeError('proxy: ownKeys must return an object')
    const n = Math.min(Math.max(Math.trunc(Number(list.length)) || 0, 0), 2 ** 32 - 1)
    const keys = []
    for (let i = 0; i < n; i++) {
      const k = list[i]
      if (typeof k !== 'string' && typeof k !== 'symbol') {
        throw new TypeError('proxy: properties must be strings or symbols')
      }
      keys.push(k)
    }
    for (let i = 1; i < keys.length; i++) {
      if (keys.indexOf(keys[i]) < i) throw new TypeError('proxy: duplicate property')
    }
    const extensible = rIsExt(t)
    const found = new NativeSet()
    for (const k of rOwnKeys(t)) {
      const td = rDesc(t, k)
      if (td === undefined || (td.configurable && extensible)) continue
      if (!keys.includes(k)) {
        throw new TypeError('proxy: target property must be present in proxy ownKeys')
      }
      found.add(k)
    }
    if (!extensible && keys.some((k) => !found.has(k))) {
      throw new TypeError(
        'proxy: property not present in target were returned by non extensible proxy',
      )
    }
    return keys
  }
  // [[Get]] with a receiver (ECMA-262 10.1.8.1), through any proxy on the prototype chain.
  const getWith = (o, k, receiver) => {
    if (receiver === o && !chainHasProxy(o)) return o[k]
    for (let depth = 0; o !== null && depth < 10000; depth++) {
      if (isProxy(o)) return proxyGet(o, k, receiver)
      const d = getDescriptor(o, k)
      if (d !== undefined) {
        if (!isAccessor(d)) return d.value
        return d.get === undefined ? undefined : nativeApply.call(d.get, receiver, [])
      }
      o = nativeGetProto(o)
    }
    return undefined
  }
  // Canonical numeric keys never fall through a typed array to its prototype.
  const typedKey = (o, k) => typeof k === 'string' && I.typedKind(o) !== undefined &&
    (k === '-0' || nativeString(+k) === k)
  // [[Set]] with a receiver (ECMA-262 10.1.9.2): the own descriptor along the chain decides,
  // and a data property lands on the receiver.
  const setWith = (o, k, v, receiver, strict) => {
    const start = o
    let d
    for (let depth = 0; depth < 10000; depth++) {
      if (o === null) break
      if (isProxy(o)) return proxySet(o, k, v, receiver, strict)
      d = getDescriptor(o, k)
      if (d !== undefined) break
      if (typedKey(o, k)) {
        if (receiver === o) o[k] = v
        return true
      }
      o = nativeGetProto(o)
    }
    if (isAccessor(d)) {
      if (d.set === undefined) {
        if (strict) throw new TypeError('no setter for property')
        return false
      }
      nativeApply.call(d.set, receiver, [v])
      return true
    }
    if (d !== undefined && !d.writable) {
      if (strict) throw new TypeError(`'${nativeString(k)}' is read-only`)
      return false
    }
    if (!isObj(receiver)) {
      if (strict) throw new TypeError('not an object')
      return false
    }
    if (receiver === start && !chainHasProxy(start)) {
      // Conversion can lock the length. Propagate conversion errors, but return false
      // when the resulting descriptor refuses the write.
      if (!strict && k === 'length' && arrayIs(receiver)) {
        return Reflect.defineProperty(receiver, k, { value: lengthValue(v) })
      }
      if (!nativeHasOwn(receiver, k) && !Object.isExtensible(receiver)) {
        if (strict) throw new TypeError('object is not extensible')
        return false
      }
      receiver[k] = v
      return true
    }
    const existing = rDesc(receiver, k)
    if (existing !== undefined) {
      if (isAccessor(existing) || !existing.writable) {
        if (strict) throw new TypeError(`'${nativeString(k)}' is read-only`)
        return false
      }
      if (isProxy(receiver)) return proxyDefineProperty(receiver, k, { value: v }, strict)
      return Reflect.defineProperty(receiver, k, { value: v })
    }
    const fresh = { value: v, writable: true, enumerable: true, configurable: true }
    if (isProxy(receiver)) return proxyDefineProperty(receiver, k, fresh, strict)
    if (!Reflect.defineProperty(receiver, k, fresh)) {
      if (strict) throw new TypeError('object is not extensible')
      return false
    }
    return true
  }
  // HasProperty through the prototype chain, asking each proxy on it.
  const hasWith = (o, k) => {
    for (let depth = 0; o !== null && depth < 10000; depth++) {
      if (isProxy(o)) return proxyHas(o, k)
      if (nativeHasOwn(o, k)) return true
      if (typedKey(o, k)) return false
      o = nativeGetProto(o)
    }
    return false
  }
  const fromDescriptor = (d) => (d === undefined ? undefined : Object.assign({}, d))
  // The enumerable own string keys, as Object.keys lists them through a proxy's traps.
  const enumerableProperties = (o, kind) => {
    const out = []
    for (const k of rOwnKeys(o)) {
      if (typeof k !== 'string') continue
      const d = rDesc(o, k)
      if (d === undefined || !d.enumerable) continue
      if (kind === 'keys') createData(out, out.length, k)
      else if (kind === 'values') createData(out, out.length, o[k])
      else createData(out, out.length, [k, o[k]])
    }
    return out
  }
  // CopyDataProperties (ECMA-262 7.3.25), through a proxy's traps and getters.
  const copyData = (target, source, excluded) => {
    for (const k of rOwnKeys(source)) {
      if (excluded.includes(k)) continue
      const d = rDesc(source, k)
      if (d === undefined || !d.enumerable) continue
      const value = source[k]
      defineProp(target, k, { value, writable: true, enumerable: true, configurable: true })
    }
    return target
  }
  // OrdinaryHasInstance (ECMA-262 7.3.21).
  const hasInstance = (C, O) => {
    if (typeof C !== 'function') return false
    const bound = I.boundData(C)
    if (bound !== undefined) return O instanceof bound[0]
    if (!isObj(O)) return false
    const P = C.prototype
    if (!isObj(P)) throw new TypeError('operand \'prototype\' property is not an object')
    for (let depth = 0; depth < 10000; depth++) {
      O = rProto(O)
      if (O === null) return false
      if (O === P) return true
    }
    return false
  }
  const proxyCall = (p, self, args) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'apply')
    if (trap === undefined) return nativeApply.call(t, self, args)
    return callTrap(trap, h, [t, self, args])
  }
  const proxyConstruct = (p, args, newTarget) => {
    const { 0: t, 1: h } = proxyParts(p)
    const trap = trapOf(h, 'construct')
    if (!isConstructor(t)) throw new TypeError('not a constructor')
    if (trap === undefined) return Reflect.construct(t, args, newTarget)
    const r = callTrap(trap, h, [t, args, newTarget])
    if (!isObj(r)) throw new TypeError('not an object')
    return r
  }
  // Integrity levels through a proxy's traps (ECMA-262 7.3.15 and 7.3.16).
  const setIntegrity = (o, frozen) => {
    proxyPreventExtensions(o, true)
    for (const k of proxyOwnKeys(o)) {
      if (!frozen) {
        proxyDefineProperty(o, k, { configurable: false }, true)
        continue
      }
      const d = proxyGetOwnProperty(o, k)
      if (d === undefined) continue
      const fixed = isAccessor(d) ? { configurable: false } : { configurable: false, writable: false }
      proxyDefineProperty(o, k, fixed, true)
    }
    return o
  }
  const testIntegrity = (o, frozen) => {
    if (proxyIsExtensible(o)) return false
    for (const k of proxyOwnKeys(o)) {
      const d = proxyGetOwnProperty(o, k)
      if (d === undefined) continue
      if (d.configurable || (frozen && isData(d) && d.writable)) return false
    }
    return true
  }
  const lookupAccessor = (o, key, half) => {
    const k = keyOf(key)
    for (let depth = 0; o && depth < 10000; depth++, o = rProto(o)) {
      const d = rDesc(o, k)
      if (d !== undefined) return isData(d) ? undefined : d[half]
    }
  }
  // The slow paths of the natives that meet a proxy, and the operations the interpreter sends
  // a proxy to (src/ops.zig).
  I.register({
    defineGetter(k, get) {
      proxyDefineProperty(this, keyOf(k), { get, enumerable: true, configurable: true }, true)
    },
    defineSetter(k, set) {
      proxyDefineProperty(this, keyOf(k), { set, enumerable: true, configurable: true }, true)
    },
    lookupGetter(k) { return lookupAccessor(this, k, 'get') },
    lookupSetter(k) { return lookupAccessor(this, k, 'set') },
    createWith: function create(proto, props) {
      return Object.defineProperties(Object.create(proto), props)
    },
    keys(o) {
      return enumerableProperties(o, 'keys')
    },
    getOwnPropertyNames(o) {
      return proxyOwnKeys(o).filter((k) => typeof k === 'string')
    },
    getOwnPropertySymbols(o) {
      return proxyOwnKeys(o).filter((k) => typeof k === 'symbol')
    },
    getOwnPropertyDescriptor(o, k) {
      return fromDescriptor(proxyGetOwnProperty(o, keyOf(k)))
    },
    defineProperty(o, k, d) {
      proxyDefineProperty(o, keyOf(k), toDescriptor(d), true)
      return o
    },
    // A descriptor with a getter or a proxy on its chain, which only JavaScript can read.
    definePlain(o, k, d) {
      return Object.defineProperty(o, k, toDescriptor(d))
    },
    defineTyped(o, k, d) {
      o[k] = d.value
      return o
    },
    getPrototypeOf(o) {
      return proxyGetPrototypeOf(o)
    },
    setPrototypeOf(o, v) {
      if (v !== null && !isObj(v)) throw new TypeError('not an object')
      proxySetPrototypeOf(o, v, true)
      return o
    },
    isExtensible(o) {
      return proxyIsExtensible(o)
    },
    preventExtensions(o) {
      proxyPreventExtensions(o, true)
      return o
    },
    freeze(o) {
      return setIntegrity(o, true)
    },
    seal(o) {
      return setIntegrity(o, false)
    },
    isFrozen(o) {
      return testIntegrity(o, true)
    },
    isSealed(o) {
      return testIntegrity(o, false)
    },
    hasOwn(o, k) {
      return rDesc(toObj(o), keyOf(k)) !== undefined
    },
    hasOwnProperty(k) {
      const key = keyOf(k)
      return rDesc(toObj(this), key) !== undefined
    },
    propertyIsEnumerable(k) {
      const key = keyOf(k)
      const d = rDesc(toObj(this), key)
      return d !== undefined && d.enumerable
    },
    getProto() {
      return proxyGetPrototypeOf(this)
    },
    setProto(v) {
      proxySetPrototypeOf(this, v, true)
    },
    setStack(value) {
      if (rDesc(this, 'stack') === undefined) createData(this, 'stack', value)
      else this.stack = value
    },
    apply(self, args) {
      callable(this)
      return nativeApply.call(this, self, argumentList(args))
    },
    isPrototypeOf(v) {
      if (!isObj(v)) return false
      for (let depth = 0; depth < 10000; depth++) {
        v = rProto(v)
        if (v === null) return false
        if (v === this) return true
      }
      return false
    },
    // The native takes this path when reading the tag runs JavaScript.
    objectToString() {
      const o = Object(this)
      const builtin = arrayIs(o) ? '[object Array]' : I.classTag(o)
      const tag = o[Symbol.toStringTag]
      return typeof tag === 'string' ? '[object ' + tag + ']' : builtin
    },
    proxyGet: function proxyGetOp(p, k, receiver) {
      return proxyGet(p, keyOf(k), receiver)
    },
    withObject(value) {
      return toObj(value)
    },
    withHas(object, name) {
      if (!(name in object)) return false
      const blocked = object[Symbol.unscopables]
      return !isObj(blocked) || !blocked[name]
    },
    withGet(object, name, strict) {
      if (name in object) return object[name]
      if (strict) throw new ReferenceError('binding no longer exists')
    },
    withSet(object, value, name, strict) {
      if (!(name in object) && strict) throw new ReferenceError('binding no longer exists')
      setWith(object, name, value, object, strict)
      return value
    },
    propertyKey(k) {
      return keyOf(primitive(k, 'string'))
    },
    superGet(k, base, receiver) {
      return getWith(base, keyOf(primitive(k, 'string')), receiver)
    },
    superSet(k, base, value, receiver) {
      if (base === null) throw new TypeError('super base is null')
      setWith(base, keyOf(primitive(k, 'string')), value, receiver, true)
      return value
    },
    superSetLoose(k, base, value, receiver) {
      if (base === null) throw new TypeError('super base is null')
      setWith(base, keyOf(primitive(k, 'string')), value, receiver, false)
      return value
    },
    publicField(o, k, value) {
      const d = { value, writable: true, enumerable: true, configurable: true }
      if (isProxy(o)) proxyDefineProperty(o, k, d, true)
      else defineProp(o, k, d)
      return o
    },
    proxySet: function proxySetOp(p, k, v, receiver) {
      proxySet(p, keyOf(k), v, receiver, true)
      return v
    },
    sloppySet(p, k, v, receiver) {
      proxySet(p, keyOf(k), v, receiver, false)
      return v
    },
    proxyHas: function proxyHasOp(k, o) {
      return hasWith(o, keyOf(k))
    },
    proxyDelete: function proxyDeleteOp(o, k, strict) {
      return proxyDelete(o, keyOf(k), strict)
    },
    proxyCall: function proxyCallOp(p, self, args) {
      return proxyCall(p, self, args)
    },
    proxyConstruct: function proxyConstructOp(p, args, newTarget) {
      return proxyConstruct(p, args, newTarget)
    },
    constructParent(parent, args, newTarget) {
      return Reflect.construct(parent, args, newTarget)
    },
    resolveGlobal(proto, name) {
      return proxyHas(proto, name) || name
    },
    readGlobal(proto, name, optional) {
      if (proxyHas(proto, name)) return proxyGet(proto, name, g)
      if (!optional) throw new ReferenceError(name + ' is not defined')
    },
    writeGlobal(proto, name, value, strict) {
      if (strict && !proxyHas(proto, name)) throw new ReferenceError(name + ' is not defined')
      proxySet(proto, name, value, g, strict)
    },
    // InstanceofOperator (ECMA-262 13.10.2).
    instanceOf: function instanceOf(v, C) {
      if (!isObj(C)) throw new TypeError("invalid 'instanceof' right operand")
      const h = C[Symbol.hasInstance]
      if (h !== undefined && h !== null && h !== functionHasInstance) {
        return !!nativeApply.call(h, C, [v])
      }
      if (typeof C !== 'function') throw new TypeError("invalid 'instanceof' right operand")
      return hasInstance(C, v)
    },
    hasInstance(v) {
      return hasInstance(this, v)
    },
    // The keys `for-in` visits on an object whose prototype chain holds a proxy.
    forInKeys: function forInKeys(o) {
      if (o === null || o === undefined) return []
      o = Object(o)
      const out = []
      const seen = new NativeSet()
      for (let depth = 0; o !== null && depth < 10000; depth++) {
        for (const k of rOwnKeys(o)) {
          if (typeof k !== 'string' || seen.has(k)) continue
          seen.add(k)
          const d = rDesc(o, k)
          if (d !== undefined && d.enumerable) createData(out, out.length, k)
        }
        o = rProto(o)
      }
      return out
    },
    // The `Symbol.iterator` method the engine calls on a proxy: it reads the real one through
    // the proxy's traps.
    proxyIterator: function proxyIterator() {
      const m = this[Symbol.iterator]
      if (typeof m !== 'function') throw new TypeError('value is not iterable')
      return nativeApply.call(m, this, [])
    },
    // IteratorClose must run both the lookup and the call inside the unwind's completion.
    iteratorClose() {
      closeNormal(this)
      return this
    },
    delegateReturn(value) {
      const method = this.return
      if (method == null) return { done: true, value }
      callable(method)
      return nativeApply.call(method, this, [value])
    },
    delegateThrow(value) {
      const method = this.throw
      if (method == null) {
        closeNormal(this)
        throw new TypeError('iterator does not have a throw method')
      }
      callable(method)
      return nativeApply.call(method, this, [value])
    },
    // Array-like sources can run JavaScript at every step, including the length check.
    arrayKeys: function keys() {
      return new ArrayLikeIterator(toObj(this), 0)
    },
    arrayValues: function values() {
      return new ArrayLikeIterator(toObj(this), 1)
    },
    arrayEntries: function entries() {
      return new ArrayLikeIterator(toObj(this), 2)
    },
    arrayNext: function next() {
      return ArrayLikeIterator.step(this)
    },
  })
  const functionHasInstance = Function.prototype[Symbol.hasInstance]

  const Reflect = {
    apply(f, self, args) {
      if (typeof f !== 'function') throw new TypeError('not a function')
      requireTarget(args)
      return nativeApply.call(f, self, args)
    },
    construct(F, args, ...rest) {
      if (!isConstructor(F)) throw new TypeError('not a constructor')
      const newTarget = rest.length > 0 ? rest[0] : F
      if (!isConstructor(newTarget)) throw new TypeError('not a constructor')
      args = argumentList(args)
      // IsConstructor already bounded this chain. Each wrapper prepends its arguments.
      while (F !== newTarget) {
        const bound = I.boundData(F)
        if (bound === undefined) break
        const list = []
        for (let i = 2; i < bound.length; i++) createData(list, list.length, bound[i])
        for (let i = 0; i < args.length; i++) createData(list, list.length, args[i])
        F = bound[0]
        args = list
      }
      if (F !== newTarget && cluster.intl && !isProxy(newTarget)) {
        const record = intlEntry(F)
        if (record) {
          const d = getDescriptor(newTarget, 'prototype')
          if (d && isData(d) && !isObj(d.value)) {
            const root = I.realmPrototype(newTarget, Object, Object.prototype)
            const defaults = intlEntry(root)
            const result = new F(...args)
            if (defaults && defaults[record.name]) setProto(result, defaults[record.name])
            return result
          }
        }
      }
      if (isProxy(F)) return proxyConstruct(F, args, newTarget)
      if (newTarget === F) return new F(...args)
      if (F === Iterator) {
        const proto = newTarget.prototype
        return Object.create(isObj(proto) ? proto : I.realmPrototype(newTarget, F, Iterator.prototype))
      }
      if (F === Object) args = []
      if (F === ArrayBuffer || F === SharedArrayBuffer) {
        const list = bufferArguments(...args)
        const proto = newTarget.prototype
        const result = new F(...list)
        const fallback = () => F === SharedArrayBuffer
          ? sharedPrototype(I.realmPrototype(newTarget, Object, Object.prototype))
          : I.realmPrototype(newTarget, F, Object.getPrototypeOf(result))
        Object.setPrototypeOf(result, isObj(proto) ? proto : fallback())
        return result
      }
      // Only base constructors allocate a receiver before entering JavaScript.
      const kind = I.closureKind(F)
      if (F === RegExp) return regexpWith(args[0], args[1], false, newTarget)
      if (kind === 1 || F === Error || (isTypedConstructor(F) && isObj(args[0]))) {
        const proto = newTarget.prototype
        // GetFunctionRealm must still reject a proxy revoked by the prototype getter.
        if (!isObj(proto)) {
          let target = newTarget
          while (isProxy(target)) target = proxyParts(target)[0]
        }
        if (kind === 1) return I.constructWith(F, args, newTarget, proto)
        const result = I.constructWith(F, args, newTarget)
        return setProto(result, isObj(proto) ? proto : I.realmPrototype(newTarget, F, F.prototype))
      }
      const o = I.constructWith(F, args, newTarget)
      if (kind === 2) return o
      const proto = newTarget.prototype
      if (F === DataView) {
        const buffer = nativeApply.call(viewBuffer, o, [])
        if (!I.isShared(buffer) && nativeApply.call(bufferDetached, buffer, [])) throw new TypeError('ArrayBuffer is detached')
        try {
          nativeApply.call(viewLength, o, [])
        } catch (e) {
          throw new RangeError('invalid view bounds')
        }
      }
      const own = Object.getPrototypeOf(o)
      const desired = isObj(proto) ? proto : I.realmPrototype(newTarget, F, own)
      if (own === F.prototype && own !== desired) {
        Object.setPrototypeOf(o, desired)
      }
      return o
    },
    defineProperty(o, k, d) {
      requireTarget(o)
      const key = keyOf(k)
      d = toDescriptor(d)
      if (isProxy(o)) return proxyDefineProperty(o, key, d, false)
      try {
        defineProp(o, key, d)
        return true
      } catch (e) {
        return false
      }
    },
    deleteProperty(o, k) {
      requireTarget(o)
      const key = keyOf(k)
      if (isProxy(o)) return proxyDelete(o, key, false)
      try {
        return delete o[key]
      } catch (e) {
        return false
      }
    },
    get(o, k, ...rest) {
      requireTarget(o)
      return getWith(o, keyOf(k), rest.length > 0 ? rest[0] : o)
    },
    getOwnPropertyDescriptor(o, k) {
      requireTarget(o)
      return getDescriptor(o, k)
    },
    getPrototypeOf(o) {
      requireTarget(o)
      return Object.getPrototypeOf(o)
    },
    has(o, k) {
      requireTarget(o)
      return hasWith(o, keyOf(k))
    },
    isExtensible(o) {
      requireTarget(o)
      return Object.isExtensible(o)
    },
    ownKeys(o) {
      requireTarget(o)
      if (isProxy(o)) return proxyOwnKeys(o)
      return ownKeys(o)
    },
    preventExtensions(o) {
      requireTarget(o)
      if (isProxy(o)) return proxyPreventExtensions(o, false)
      try { Object.preventExtensions(o) } catch (error) {
        if (typedKind(o) !== undefined) return false
        throw error
      }
      return true
    },
    set(o, k, v, ...rest) {
      requireTarget(o)
      return setWith(o, keyOf(k), v, rest.length > 0 ? rest[0] : o, false)
    },
    setPrototypeOf(o, p) {
      requireTarget(o)
      if (p !== null && !isObj(p)) throw new TypeError('not an object')
      if (isProxy(o)) return proxySetPrototypeOf(o, p, false)
      try {
        Object.setPrototypeOf(o, p)
        return true
      } catch (e) {
        return false
      }
    },
  }
  for (const k of Object.keys(Reflect)) defineProp(Reflect, k, { enumerable: false })
  defineProp(Reflect, Symbol.toStringTag, { value: 'Reflect', configurable: true })
  defineProp(g, 'Reflect', { value: Reflect, writable: true, configurable: true })

  // Promises follow ECMA-262 27.2: each static method takes its constructor from `this`
  // through NewPromiseCapability, and `then` from SpeciesConstructor. The natives `then`,
  // `resolve`, and `reject` serve the realm's Promise and redirect here for any other.
  const performThen = I.performThen
  const isPromise = I.isPromise
  const capabilityExecutor = (slots) => (resolve, reject) => {
    if (slots.resolve !== undefined) throw new TypeError('resolve already set')
    if (slots.reject !== undefined) throw new TypeError('reject already set')
    slots.resolve = resolve
    slots.reject = reject
  }
  // NewPromiseCapability (ECMA-262 27.2.1.5).
  const newCapability = (C) => {
    if (!isConstructor(C)) throw new TypeError('not a constructor')
    const slots = { resolve: undefined, reject: undefined }
    const promise = new C(capabilityExecutor(slots))
    callable(slots.resolve)
    callable(slots.reject)
    return { promise, resolve: slots.resolve, reject: slots.reject }
  }
  // PromiseResolve (ECMA-262 27.2.4.7.1).
  const promiseResolve = (C, x) => {
    if (isPromise(x) && x.constructor === C) return x
    const cap = newCapability(C)
    const resolve = cap.resolve
    resolve(x)
    return cap.promise
  }
  const settleWith = (cap, h, ok) => {
    if (typeof h !== 'function') return ok ? (v) => cap.resolve(v) : (e) => cap.reject(e)
    return (v) => {
      let r
      try {
        r = h(v)
      } catch (e) {
        cap.reject(e)
        return
      }
      cap.resolve(r)
    }
  }
  const finallyThen = (C, f) => (value) => promiseResolve(C, f()).then(() => value)
  const finallyCatch = (C, f) => (reason) =>
    promiseResolve(C, f()).then(() => {
      throw reason
    })
  I.register({
    resolveThen: function resolveThen(value) {
      let then
      try {
        then = value.then
      } catch (e) {
        return I.resolveThen(this, value, e, true)
      }
      return I.resolveThen(this, value, then, false)
    },
    promiseThen: function then(onFulfilled, onRejected) {
      const C = speciesOf(this, Promise)
      if (C === Promise) return performThen(this, onFulfilled, onRejected)
      const cap = newCapability(C)
      performThen(this, settleWith(cap, onFulfilled, true), settleWith(cap, onRejected, false))
      return cap.promise
    },
    promiseResolve: function resolve(x) {
      if (!isObj(this)) throw new TypeError('not an object')
      return promiseResolve(this, x)
    },
    promiseReject: function reject(r) {
      if (!isObj(this)) throw new TypeError('not an object')
      const cap = newCapability(this)
      const reject = cap.reject
      reject(r)
      return cap.promise
    },
  })
  define(Promise.prototype, {
    catch(f) {
      return this.then(undefined, f)
    },
    finally(f) {
      if (!isObj(this)) throw new TypeError('not an object')
      const C = speciesOf(this, Promise)
      if (typeof f !== 'function') return this.then(f, f)
      return this.then(finallyThen(C, f), finallyCatch(C, f))
    },
  })
  // The native species getter, which the natives recognize as Promise's own.
  Object.defineProperty(Promise, Symbol.species, {
    get: Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Int8Array), Symbol.species).get,
    configurable: true,
  })

  // Only an abrupt completion after a successful step closes the iterator.
  const combine = (C, iterable, mode) => {
    if (mode === 'all' && I.promiseAllReady(C, iterable)) return combineReady(C, iterable)
    const { promise, resolve, reject } = newCapability(C)
    let it, open = false
    try {
      const resolveFn = C.resolve
      callable(resolveFn)
      it = nativeApply.call(iterable[Symbol.iterator], iterable, [])
      if (!isObj(it)) throw new TypeError('not an object')
      const next = it.next
      const values = []
      const count = { left: 1 }
      const finish = mode === 'any' ? () => reject(I.aggregate(values)) : resolve
      for (let i = 0; ; i++) {
        const step = nativeApply.call(next, it, [])
        if (!isObj(step)) throw new TypeError('iterator must return an object')
        if (step.done) break
        const value = step.value
        open = true
        const p = resolveFn.call(C, value)
        if (mode === 'race') p.then(resolve, reject)
        else {
          I.createData(values, i, undefined)
          count.left++
          const put = allElement(values, i, count, finish)
          if (mode === 'any') p.then(resolve, put)
          else if (mode === 'all') p.then(put, reject)
          else settleElement(p, put)
        }
        open = false
      }
      if (mode !== 'race' && --count.left === 0) finish(values)
    } catch (e) {
      if (open) closeQuiet(it)
      reject(e)
    }
    return promise
  }
  // Promise.all over an array that `promiseAllReady` accepts. Its iterator, PromiseResolve and
  // species lookups read only data and run no JavaScript, so the loop reads the elements and
  // adds each reaction directly, in the same order.
  const combineReady = (C, list) => {
    const { promise, resolve, reject } = newCapability(C)
    try {
      const values = []
      // The element functions share the values, the result's resolve function and the count
      // of elements left, which starts at 1 for the loop itself.
      const state = [values, resolve, 1]
      for (let i = 0; i < list.length; i++) {
        I.createData(values, i, undefined)
        state[2]++
        performThen(list[i], I.promiseAllElement(state, i), reject)
      }
      if (--state[2] === 0) resolve(values)
    } catch (e) {
      reject(e)
    }
    return promise
  }
  // Each element function settles its slot once. `count.left` starts at 1 for the loop itself.
  const allElement = (values, i, count, finish) => {
    let called = false
    return (x) => {
      if (called) return undefined
      called = true
      values[i] = x
      if (--count.left === 0) return finish(values)
      return undefined
    }
  }
  const settleElement = (p, put) => {
    p.then((value) => put({ status: 'fulfilled', value }), (reason) => put({ status: 'rejected', reason }))
  }
  // PerformPromiseAllKeyed (proposal-await-dictionary): each own enumerable key, in key order.
  const combineKeyed = (C, promises, settled) => {
    const cap = newCapability(C)
    try {
      const resolveFn = C.resolve
      callable(resolveFn)
      if (!isObj(promises)) throw new TypeError('not an object')
      const keys = []
      const values = []
      const count = { left: 1 }
      const result = () => {
        const out = Object.create(null)
        for (let i = 0; i < keys.length; i++) I.createData(out, keys[i], values[i])
        return out
      }
      const done = () => cap.resolve(result())
      for (const key of Reflect.ownKeys(promises)) {
        const d = Reflect.getOwnPropertyDescriptor(promises, key)
        if (d === undefined || !d.enumerable) continue
        const value = promises[key]
        const i = keys.length
        keys.push(key)
        values.push(undefined)
        const next = resolveFn.call(C, value)
        count.left++
        const put = allElement(values, i, count, done)
        if (settled) settleElement(next, put)
        else next.then(put, cap.reject)
      }
      if (--count.left === 0) cap.resolve(result())
    } catch (e) {
      cap.reject(e)
    }
    return cap.promise
  }
  define(Promise, {
    all(iterable) {
      return combine(this, iterable, 'all')
    },
    allKeyed(promises) {
      return combineKeyed(this, promises, false)
    },
    allSettled(iterable) {
      return combine(this, iterable, 'settled')
    },
    allSettledKeyed(promises) {
      return combineKeyed(this, promises, true)
    },
    any(iterable) {
      return combine(this, iterable, 'any')
    },
    race(iterable) {
      return combine(this, iterable, 'race')
    },
    try(f, ...args) {
      if (!isObj(this)) throw new TypeError('not an object')
      let result
      try {
        result = f(...args)
      } catch (e) {
        const cap = newCapability(this)
        const reject = cap.reject
        reject(e)
        return cap.promise
      }
      return promiseResolve(this, result)
    },
    withResolvers() {
      return newCapability(this)
    },
  })

  // A functional replacement, through captured functions only, since user code may delete
  // or poison the Array and String methods.
  const stringSlice = String.prototype.slice
  const replaceWith = (string, pattern, f, all) => {
    const s = String(string)
    const matches = I.matches(s, pattern, all)
    let out = ''
    let last = 0
    for (let i = 0; i < matches.length; i++) {
      const m = matches[i]
      const replacement = nativeApply.call(f, undefined, I.replaceArgs(m, s))
      out += stringSlice.call(s, last, m.index) + `${replacement}`
      last = m.index + m[0].length
    }
    return out + stringSlice.call(s, last)
  }

  define(String, {
    raw(strings, ...subs) {
      const r = toObj(toObj(strings).raw)
      const n = toLength(+r.length)
      let out = ''
      for (let i = 0; i < n; i++) {
        out += toStr(r[i])
        if (i + 1 < n && i < subs.length) out += toStr(subs[i])
      }
      return out
    },
  })
  // Locale-free date formatting uses UTC for both the local time and timezone data.
  const pad = (n, w) => String(n).padStart(w, '0')
  const localeDate = (d) => {
    const y = d.getUTCFullYear()
    const year = y < 0 ? '-' + pad(-y, 4) : pad(y, 4)
    return `${pad(d.getUTCMonth() + 1, 2)}/${pad(d.getUTCDate(), 2)}/${year}`
  }
  const localeTime = (d) => {
    const h = d.getUTCHours()
    const m = `${pad(d.getUTCMinutes(), 2)}:${pad(d.getUTCSeconds(), 2)}`
    return `${pad(h % 12 === 0 ? 12 : h % 12, 2)}:${m} ${h < 12 ? 'AM' : 'PM'}`
  }
  const dateTime = Date.prototype.getTime
  const locale = (name, f) => {
    return { [name]() {
      if (dateTime.call(this) !== dateTime.call(this)) return 'Invalid Date'
      return f(this)
    } }[name]
  }
  define(Date.prototype, {
    toLocaleString: locale('toLocaleString', (d) => `${localeDate(d)}, ${localeTime(d)}`),
    toLocaleDateString: locale('toLocaleDateString', localeDate),
    toLocaleTimeString: locale('toLocaleTimeString', localeTime),
    toGMTString: Date.prototype.toUTCString,
    getYear() {
      const t = dateTime.call(this)
      return t !== t ? t : this.getUTCFullYear() - 1900
    },
    setYear(y) {
      const n = Number(y)
      const t = dateTime.call(this)
      if (n !== n) return this.setTime(NaN)
      const year = Math.trunc(n)
      const full = year >= 0 && year <= 99 ? 1900 + year : year
      if (t !== t) this.setTime(0)
      return this.setUTCFullYear(full)
    },
  })

  // JSON.parse with a reviver (ECMA-262 25.5.1.1 and the JSON.parse source text access
  // proposal): the native parse, then InternalizeJSONProperty over records of the text. A
  // record holds a parsed value and, for a primitive, its source text, or the records of an
  // array's elements or an object's members. Both walks keep explicit stacks.
  const jsonRecords = (text) => {
    const root = { items: null, source: undefined, value: undefined }
    const open = []
    let pending = root
    let key
    let i = 0
    const place = (rec) => {
      if (open.length === 0) return
      const top = open[open.length - 1]
      if (arrayIs(top.items)) top.items.push(rec)
      else top.items.set(key, rec)
    }
    while (i < text.length) {
      const ch = text[i]
      if (ch === ' ' || ch === '\t' || ch === '\n' || ch === '\r' || ch === ',' || ch === ':') {
        i++
        continue
      }
      if (ch === '[' || ch === '{') {
        const rec = pending ?? { items: null, source: undefined, value: undefined }
        rec.items = ch === '[' ? [] : new NativeMap()
        place(rec)
        open.push(rec)
        pending = null
        i++
        if (ch === '{') key = undefined
        continue
      }
      if (ch === ']' || ch === '}') {
        open.pop()
        const outer = open[open.length - 1]
        if (outer !== undefined && !arrayIs(outer.items)) key = undefined
        i++
        continue
      }
      let end = i + 1
      if (ch === '"') {
        while (text[end] !== '"') end += text[end] === '\\' ? 2 : 1
        end++
      } else {
        while (end < text.length && !' \t\n\r,]}:'.includes(text[end])) end++
      }
      const source = text.slice(i, end)
      i = end
      const top = open[open.length - 1]
      const isKey = top !== undefined && !arrayIs(top.items) && key === undefined
      if (isKey) {
        key = I.jsonParse(source)
        continue
      }
      const rec = pending ?? { items: null, source: undefined, value: undefined }
      rec.source = source
      place(rec)
      pending = null
      if (top !== undefined && !arrayIs(top.items)) key = undefined
    }
    return root
  }
  // Fills each record's `value` with the parsed value it describes.
  const jsonBind = (root, value) => {
    const work = [[root, value]]
    while (work.length > 0) {
      const [rec, v] = work.pop()
      rec.value = v
      if (rec.items === null) continue
      if (arrayIs(rec.items)) {
        for (let i = 0; i < rec.items.length; i++) work.push([rec.items[i], v[i]])
      } else {
        for (const [k, child] of rec.items) work.push([child, v[k]])
      }
    }
  }
  const jsonChild = (rec, holderValue, k) => {
    if (rec === undefined || rec.items === null || rec.value !== holderValue) return undefined
    return (arrayIs(rec.items) ? rec.items[k] : rec.items.get(k)) ?? undefined
  }
  const jsonContext = (rec, v) => {
    const ctx = {}
    if (rec !== undefined && rec.items === null && Object.is(rec.value, v)) ctx.source = rec.source
    return ctx
  }
  const internalize = (root, rec, reviver) => {
    const done = Symbol('done')
    const frames = [{ holder: root, key: '', rec, keys: null, i: 0, val: done }]
    let result
    while (frames.length > 0) {
      const f = frames[frames.length - 1]
      if (f.val === done) {
        f.val = f.holder[f.key]
        if (isObj(f.val)) {
          f.keys = arrayIs(f.val)
            ? Array.from({ length: f.val.length }, (_, j) => String(j))
            : Object.keys(f.val)
        }
      }
      if (f.keys !== null && f.i < f.keys.length) {
        const k = f.keys[f.i++]
        const child = jsonChild(f.rec, f.val, arrayIs(f.val) ? Number(k) : k)
        frames.push({ holder: f.val, key: k, rec: child, keys: null, i: 0, val: done })
        continue
      }
      frames.pop()
      const out = nativeApply.call(reviver, f.holder, [f.key, f.val, jsonContext(f.rec, f.val)])
      if (frames.length === 0) {
        result = out
        break
      }
      if (out === undefined) Reflect.deleteProperty(f.holder, f.key)
      else Reflect.defineProperty(f.holder, f.key, {
        value: out, writable: true, enumerable: true, configurable: true,
      })
    }
    return result
  }
  I.register({
    jsonParse: {
      parse(text, reviver) {
        const source = nativeString(text)
        const value = I.jsonParse(source)
        const rec = jsonRecords(source)
        jsonBind(rec, value)
        return internalize({ '': value }, rec, reviver)
      },
    }.parse,
  })
  // The native JSON.stringify walk serves every value
  // whose only toJSON method is Date's, and returns itself when it meets another call.
  const nativeStringify = I.stringify
  const unbox = I.unbox
  const isRawJSON = JSON.isRawJSON
  const maxJsonDepth = 1024
  const appendJson = (items, value) => createData(items, items.length, value)

  // The replacer array as a list of unique keys, from strings, numbers, and their boxes.
  const propertyList = (replacer) => {
    const list = []
    const length = lengthOf(replacer)
    for (let i = 0; i < length; i++) {
      const v = replacer[i]
      const u = unbox(v)
      const t = typeof u
      if (t !== 'string' && t !== 'number') continue
      const k = String(v)
      if (!list.includes(k)) appendJson(list, k)
    }
    return list
  }

  // Boxed strings and numbers run their conversion hooks, even for the space argument.
  const jsonPrimitive = (v) => {
    const u = unbox(v)
    if (u === v) return v
    if (typeof u === 'number') return +primitive(v, 'number')
    if (typeof u === 'string') return `${primitive(v, 'string')}`
    return typeof u === 'symbol' ? v : u
  }
  const gapOf = (space) => {
    const s = jsonPrimitive(space)
    if (typeof s === 'number') return ' '.repeat(Math.min(10, Math.max(0, Math.trunc(s) || 0)))
    if (typeof s === 'string') return s.slice(0, 10)
    return ''
  }

  // SerializeJSONProperty applies toJSON before calling the replacer with its result.
  const jsonCheck = (replacer, holder, key, v) => {
    if (v !== null && (typeof v === 'object' || typeof v === 'function' || typeof v === 'bigint')) {
      const f = v.toJSON
      if (typeof f === 'function') v = f.call(v, key)
    }
    if (replacer !== undefined) v = replacer.call(holder, key, v)
    const t = typeof v
    if (t === 'bigint' || (t === 'object' && v !== null && typeof unbox(v) === 'bigint')) {
      throw new TypeError('BigInt are forbidden in JSON.stringify')
    }
    if (v === null || t === 'object' || t === 'string' || t === 'number' || t === 'boolean') {
      return v
    }
    return undefined
  }

  // The whole serialization in JavaScript, depth first with an explicit stack of frames.
  const serialize = (value, replacer, list, gap) => {
    const out = []
    const frames = []
    const seen = []
    const emit = (v, indent) => {
      const u = jsonPrimitive(v)
      if (u === null || typeof u !== 'object' || isRawJSON(u)) {
        appendJson(out, nativeStringify(u))
        return
      }
      if (frames.length >= maxJsonDepth) throw new RangeError('Maximum call stack size exceeded')
      if (seen.includes(u)) throw new TypeError('circular reference')
      appendJson(seen, u)
      const isArray = arrayIs(u)
      const keys = isArray ? undefined : list !== undefined ? list : Object.keys(u)
      const len = isArray ? u.length : keys.length
      appendJson(out, isArray ? '[' : '{')
      appendJson(frames, { any: false, i: 0, indent: indent + gap, keys, len, outer: indent, v: u })
    }
    const root = jsonCheck(replacer, { '': value }, '', value)
    if (root === undefined) return undefined
    emit(root, '')
    while (frames.length > 0) {
      const f = frames[frames.length - 1]
      if (f.i >= f.len) {
        if (f.any && gap !== '') appendJson(out, '\n' + f.outer)
        appendJson(out, f.keys === undefined ? ']' : '}')
        frames.pop()
        seen.pop()
        continue
      }
      const i = f.i++
      const sep = gap === '' ? '' : '\n' + f.indent
      if (f.keys === undefined) {
        appendJson(out, (i > 0 ? ',' : '') + sep)
        f.any = true
        const e = jsonCheck(replacer, f.v, String(i), f.v[i])
        emit(e === undefined ? null : e, f.indent)
        continue
      }
      const k = f.keys[i]
      const e = jsonCheck(replacer, f.v, k, f.v[k])
      if (e === undefined) continue
      appendJson(out, (f.any ? ',' : '') + sep + nativeStringify(k) + (gap === '' ? ':' : ': '))
      f.any = true
      emit(e, f.indent)
    }
    return nativeApply.call(arrayJoin, out, [''])
  }

  define(JSON, {
    stringify(value, replacer, space) {
      const fn = typeof replacer === 'function' ? replacer : undefined
      const list = fn === undefined && arrayIs(replacer) ? propertyList(replacer) : undefined
      const gap = gapOf(space)
      if (fn === undefined) {
        const r = nativeStringify(value, list, gap === '' ? undefined : gap)
        if (r !== nativeStringify) return r
      }
      return serialize(value, fn, list, gap)
    },
  })

  // Slow paths. A native that would have to run a getter or a toString in JavaScript runs one
  // of these in its place, with its own `this` and arguments (Vm.slowPath in src/vm.zig).
  // The interpreter calls `str`, `add`, and `copyProps` for templates, `+`, and spread.
  const nativeString = String
  const nativeNumber = Number
  const nativeBigInt = BigInt
  const nativeAsIntN = BigInt.asIntN
  const nativeAsUintN = BigInt.asUintN
  const primitive = (v, hint) => {
    if (v === null || (typeof v !== 'object' && typeof v !== 'function')) return v
    const exotic = v[Symbol.toPrimitive]
    if (exotic !== undefined && exotic !== null) {
      if (typeof exotic !== 'function') throw new TypeError('toPrimitive')
      const r = exotic.call(v, hint)
      if (r === null || (typeof r !== 'object' && typeof r !== 'function')) return r
      throw new TypeError('toPrimitive')
    }
    return ordinaryPrimitive(v, hint)
  }
  const ordinaryPrimitive = (v, hint) => {
    const order = hint === 'string' ? ['toString', 'valueOf'] : ['valueOf', 'toString']
    for (let i = 0; i < 2; i++) {
      const f = v[order[i]]
      if (typeof f !== 'function') continue
      const r = f.call(v)
      if (r === null || (typeof r !== 'object' && typeof r !== 'function')) return r
    }
    throw new TypeError('toPrimitive')
  }
  const datePrimitive = {
    [Symbol.toPrimitive](hint) {
      thisObject(this)
      if (hint === 'default') hint = 'string'
      if (hint !== 'string' && hint !== 'number') throw new TypeError('invalid hint')
      return ordinaryPrimitive(this, hint)
    },
  }[Symbol.toPrimitive]
  Object.defineProperty(datePrimitive, 'name', { value: '[Symbol.toPrimitive]' })
  Object.defineProperty(Date.prototype, Symbol.toPrimitive, {
    value: datePrimitive, configurable: true,
  })
  // A coercion may change the receiver. Compute from its original time, and leave any
  // changes intact when the original time was invalid (except for setFullYear).
  const setTime = Date.prototype.setTime
  for (const field of ['FullYear', 'Month', 'Date', 'Hours', 'Minutes', 'Seconds', 'Milliseconds']) {
    const key = 'set' + field
    const setter = Date.prototype[key]
    const count = setter.length
    I.register({
      [key](...args) {
        const time = dateTime.call(this)
        if (args.length > count) args.length = count
        for (let i = 0; i < args.length; i++) args[i] = +args[i]
        if (time !== time && field !== 'FullYear') return time
        return setTime.call(this, setter.apply(new Date(time), args))
      },
    })
  }
  const toInteger = (v) => {
    const n = Number(v)
    return n !== n ? 0 : Math.trunc(n)
  }
  define(A, {
    with(index, value) {
      const o = toObj(this)
      const len = lengthOf(o)
      const n = toInteger(index)
      const k = n < 0 ? len + n : n
      if (k < 0 || k >= len) throw new RangeError(`invalid array index: ${k}`)
      const out = new Array(arrayLength(len))
      for (let i = 0; i < len; i++) createData(out, i, i === k ? value : o[i])
      return out
    },
    toSpliced(start, skip, ...items) {
      const o = toObj(this)
      const len = lengthOf(o)
      const s = relativeIndex(start, len, 0)
      const n = deleteCount(arguments.length, skip, len - s)
      const size = len - n + items.length
      growTo(size)
      const out = new Array(arrayLength(size))
      for (let i = 0; i < s; i++) createData(out, i, o[i])
      for (let i = 0; i < items.length; i++) createData(out, s + i, items[i])
      for (let i = s + n; i < len; i++) createData(out, i - n + items.length, o[i])
      return out
    },
    copyWithin(target, start, end = undefined) {
      const o = toObj(this)
      const len = lengthOf(o)
      let to = relativeIndex(target, len, 0)
      let from = relativeIndex(start, len, 0)
      const last = relativeIndex(end, len, len)
      let count = Math.min(last - from, len - to)
      if (from < to && to < from + count) {
        from += count - 1
        to += count - 1
        while (count-- > 0) moveElement(o, from--, to--)
      } else {
        while (count-- > 0) moveElement(o, from++, to++)
      }
      return o
    },
    toLocaleString() {
      const o = toObj(this)
      const len = lengthOf(o)
      let out = ''
      for (let i = 0; i < len; i++) {
        if (i > 0) out += ','
        const v = o[i]
        if (v !== undefined && v !== null) {
          const result = typeof Intl === 'object'
            ? v.toLocaleString(arguments[0], arguments[1]) : v.toLocaleString()
          out += nativeString(primitive(result, 'string'))
        }
      }
      return out
    },
  })
  const SP = String.prototype
  const html = (tag, attr) => {
    const methods = {
      wrap() {
        if (this === null || this === undefined) throw new TypeError('invalid string receiver')
        return `<${tag}>${this}</${tag}>`
      },
      attribute(value) {
        if (this === null || this === undefined) throw new TypeError('invalid string receiver')
        const text = `${this}`
        return `<${tag} ${attr}="${`${value}`.replaceAll('"', '&quot;')}">${text}</${tag}>`
      },
    }
    return attr === undefined ? methods.wrap : methods.attribute
  }
  defineProp(SP, 'trimLeft', { value: SP.trimStart, writable: true, configurable: true })
  defineProp(SP, 'trimRight', { value: SP.trimEnd, writable: true, configurable: true })
  const tags = [
    ['anchor', 'a', 'name'], ['big', 'big'], ['blink', 'blink'], ['bold', 'b'], ['fixed', 'tt'],
    ['fontcolor', 'font', 'color'], ['fontsize', 'font', 'size'], ['italics', 'i'], ['link', 'a', 'href'],
    ['small', 'small'], ['strike', 'strike'], ['sub', 'sub'], ['sup', 'sup'],
  ]
  for (const [name, tag, attr] of tags) {
    const f = html(tag, attr)
    defineProp(f, 'name', { value: name })
    defineProp(SP, name, { value: f, writable: true, configurable: true })
  }
  const sumExact = I.sumExact
  define(Math, {
    // Math.sumPrecise: the exact sum of the numbers an iterable yields, rounded once
    // (src/sum.zig). A value that is not a number closes the iterator.
    sumPrecise(items) {
      if (items === null || items === undefined || typeof items[Symbol.iterator] !== 'function') {
        throw new TypeError('value is not iterable')
      }
      const list = []
      for (const v of items) {
        if (typeof v !== 'number') throw new TypeError('not a number')
        list.push(v)
      }
      return sumExact(list)
    },
  })
  define(Array, {
    // Array.fromAsync (ECMA-262 2026): awaits each value of an async iterable, a sync
    // iterable, or an array-like, and each result of the mapping function.
    fromAsync(items, ...rest) {
      return fromAsync(this, items, rest[0], rest[1])
    },
  })
  const fromAsync = async (C, items, f, self) => {
    if (f !== undefined) callable(f)
    const method = items[Symbol.asyncIterator]
    const sync = method === undefined || method === null
    const get = sync ? items[Symbol.iterator] : method
    if (get === undefined || get === null) {
      const n = toLength(+items.length)
      const out = isConstructor(C) ? new C(n) : new Array(n)
      for (let i = 0; i < n; i++) {
        const v = await items[i]
        createData(out, i, f === undefined ? v : await nativeApply.call(f, self, [v, i]))
      }
      out.length = n
      return out
    }
    callable(get)
    const out = isConstructor(C) ? new C() : []
    const iterator = nativeApply.call(get, items, [])
    if (!isObj(iterator)) throw new TypeError('not an object')
    const it = sync ? fromSync(iterator) : iterator
    const next = it.next
    let i = 0
    while (true) {
      const step = await nativeApply.call(next, it, [])
      if (!isObj(step)) throw new TypeError('iterator must return an object')
      if (step.done) break
      const v = step.value
      try {
        createData(out, i, f === undefined ? v : await nativeApply.call(f, self, [v, i]))
      } catch (e) {
        try {
          const close = it.return
          if (close !== undefined && close !== null) await nativeApply.call(close, it, [])
        } catch {}
        throw e
      }
      i++
    }
    out.length = i
    return out
  }
  // AddEntriesFromIterable closes on entry access or insertion, never on a failed step.
  function fillMap(src) {
    const set = this.set
    callable(set)
    for (const entry of src) {
      if (!isObj(entry)) throw new TypeError('iterator value is not an entry object')
      applyIntrinsic(set, this, [entry[0], entry[1]])
    }
    return this
  }
  function fillSet(src) {
    const add = this.add
    callable(add)
    for (const value of src) applyIntrinsic(add, this, [value])
    return this
  }
  I.register({ Map: fillMap, Set: fillSet, WeakMap: fillMap, WeakSet: fillSet })
  const keyFor = Symbol.keyFor
  for (const C of [Map, WeakMap]) {
    const { get, has, set } = C.prototype
    define(C.prototype, {
      getOrInsert(key, value) {
        if (has.call(this, key)) return get.call(this, key)
        set.call(this, key, value)
        return value
      },
      getOrInsertComputed(key, f) {
        const present = has.call(this, key)
        callable(f)
        if (present) return get.call(this, key)
        if (C === WeakMap && !isObj(key) && !(typeof key === 'symbol' && keyFor(key) === undefined)) {
          throw new TypeError('invalid value used as WeakMap key')
        }
        const value = f(key === 0 ? 0 : key)
        set.call(this, key, value)
        return value
      },
    })
  }
  // Iterator helpers (ECMA-262 27.1.4) wait at each yield until the next request arrives.
  // Each helper is a generator whose prototype becomes the Iterator Helper prototype. Its
  // first `yield` runs at once and stands outside every `try`, so `return()` on a fresh
  // helper completes it, and only then closes the underlying iterators, as
  // %IteratorHelperPrototype%.return does in suspended-start. A return at a later yield
  // closes them with a return completion, and a callback's error closes them ignoring
  // their errors. An error of the underlying `next` or of reading a result closes nothing.
  const IteratorProto = Iterator.prototype
  const genProto = Object.getPrototypeOf((function* () {})())
  const genNext = genProto.next
  const genReturn = genProto.return
  // A private field holds per-object state that a program cannot see and that dies with its
  // object, which a WeakMap with strong keys would keep alive. The base constructor returns
  // the object it receives, so a subclass stamps its fields onto that object.
  const Stamp = class {
    constructor(o) {
      return o
    }
  }
  // CreateArrayIterator (ECMA-262 23.1.5.1) shares the native iterator prototype.
  const arrayIteratorProto = nativeGetProto([].values())
  class ArrayLikeIterator extends Stamp {
    #source
    #kind
    #index = 0
    constructor(source, kind) {
      super(Object.create(arrayIteratorProto))
      this.#source = source
      this.#kind = kind
    }
    static step(it) {
      if (!isObj(it) || !(#source in it)) throw new TypeError('not an iterator')
      const o = it.#source
      const i = it.#index
      if (o === undefined || i >= lengthOf(o)) {
        it.#source = undefined
        return { value: undefined, done: true }
      }
      it.#index = i + 1
      if (it.#kind === 0) return { value: i, done: false }
      const v = o[i]
      return { value: it.#kind === 1 ? v : [i, v], done: false }
    }
  }
  // Each helper's state: the function that closes it in suspended-start, or false once
  // it started.
  const cluster = child ? I.realmSlots : {
    __proto__: null, brands: new WeakMap(), waiters: new WeakMap(), shared: new WeakMap(),
    helpers: new WeakMap(), wrappers: new WeakMap(), matches: new WeakMap(),
  }
  const getHelper = WeakMap.prototype.get.bind(cluster.helpers)
  const setHelper = WeakMap.prototype.set.bind(cluster.helpers)
  const helperProto = Object.create(IteratorProto)
  const helperState = (o) => {
    const state = getHelper(o)
    if (!state) throw new TypeError('not an Iterator Helper')
    return state
  }
  define(helperProto, {
    next() {
      const state = helperState(this)
      state.start = false
      return genNext.call(state.gen)
    },
    return() {
      const state = helperState(this)
      const start = state.start
      if (start === false) return genReturn.call(state.gen)
      state.start = false
      genReturn.call(state.gen)
      start()
      return { value: undefined, done: true }
    },
  })
  Object.defineProperty(helperProto, Symbol.toStringTag, { value: 'Iterator Helper', configurable: true })
  const direct = (o) => {
    if (o === null || (typeof o !== 'object' && typeof o !== 'function')) throw new TypeError('not an object')
    return { it: o, next: o.next }
  }
  const closeIter = (it) => {
    const r = it.return
    if (r !== undefined && r !== null) r.call(it)
  }
  // IteratorClose with a normal or return completion: the result of `return` must be an
  // object.
  const closeNormal = (it) => {
    const m = it.return
    if (m === undefined || m === null) return
    callable(m)
    if (!isObj(nativeApply.call(m, it, []))) throw new TypeError('iterator result is not an object')
  }
  // IteratorClose with a throw completion, which ignores every error of the close.
  const closeQuiet = (it) => {
    try {
      const m = it.return
      if (m !== undefined && m !== null) m.call(it)
    } catch (e) {}
  }
  const stepIter = (d) => {
    const r = d.next.call(d.it)
    if (r === null || (typeof r !== 'object' && typeof r !== 'function')) {
      throw new TypeError('iterator must return an object')
    }
    return r
  }
  // Starts generator `gen` as a helper that `close` closes in suspended-start.
  const helper = (gen, close) => {
    genNext.call(gen)
    const result = Object.create(helperProto)
    setHelper(result, { gen, start: close })
    return result
  }
  const thisIter = (o) => {
    if (!isObj(o)) throw new TypeError('not an object')
    return o
  }
  const callableOrClose = (o, f) => {
    if (typeof f !== 'function') {
      closeQuiet(o)
      throw new TypeError('not a function')
    }
  }
  // Calls `f` on a value and the counter, closing the iterator when it throws.
  const callOrClose = (d, f, v, i) => {
    try {
      return f(v, i)
    } catch (e) {
      closeQuiet(d.it)
      throw e
    }
  }
  // The limit of take and drop (27.1.4.4 and 27.1.4.12, steps 3 to 9).
  const helperLimit = (o, limit) => {
    let n
    try {
      n = +limit
    } catch (e) {
      closeQuiet(o)
      throw e
    }
    if (n !== n || (n > 9007199254740991 && n !== Infinity) || Math.trunc(n) < 0) {
      closeQuiet(o)
      throw new RangeError('must be positive')
    }
    return Math.trunc(n)
  }
  // The size of chunks and windows (iterator-chunking): an integral Number in [1, 2**32 - 1].
  const chunkingSize = (o, size, name) => {
    let error
    if (typeof size !== 'number' || size - size !== 0 || Math.trunc(size) !== size) {
      error = new TypeError(name + ' is not an integral number')
    } else if (size < 1 || size > 4294967295) error = new RangeError(name + ' out of range')
    if (error !== undefined) {
      closeQuiet(o)
      throw error
    }
    return size
  }
  function* mapGen(d, f, keep) {
    yield
    for (let i = 0; ; i++) {
      const r = stepIter(d)
      if (r.done) return
      const v = r.value
      const out = callOrClose(d, f, v, i)
      if (keep && !out) continue
      let resumed = false
      try {
        yield keep ? v : out
        resumed = true
      } finally {
        if (!resumed) closeNormal(d.it)
      }
    }
  }
  function* limitGen(d, limit, skip) {
    yield
    for (let left = skip; left > 0; ) {
      if (left !== Infinity) left--
      if (stepIter(d).done) return
    }
    for (let left = limit; ; ) {
      if (left === 0) {
        closeNormal(d.it)
        return
      }
      if (left !== Infinity) left--
      const r = stepIter(d)
      if (r.done) return
      const v = r.value
      let resumed = false
      try {
        yield v
        resumed = true
      } finally {
        if (!resumed) closeNormal(d.it)
      }
    }
  }
  const flattenable = (v) => {
    if (v === null || (typeof v !== 'object' && typeof v !== 'function')) {
      throw new TypeError('not an object')
    }
    const m = v[Symbol.iterator]
    return direct(m === undefined || m === null ? v : m.call(v))
  }
  // A return at a yield of flatMap closes the inner iterator first (27.1.4.7, step
  // 5.b.viii.4.b), and an error of that close closes the outer one ignoring its errors.
  const closeFlat = (inner, d) => {
    try {
      closeNormal(inner.it)
    } catch (e) {
      closeQuiet(d.it)
      throw e
    }
    closeNormal(d.it)
  }
  function* flatMapGen(d, f) {
    yield
    for (let i = 0; ; i++) {
      const r = stepIter(d)
      if (r.done) return
      const v = r.value
      const inner = callOrClose(d, (x, k) => flattenable(f(x, k)), v, i)
      for (;;) {
        let s
        try {
          s = stepIter(inner)
          if (s.done) break
          s = s.value
        } catch (e) {
          closeQuiet(d.it)
          throw e
        }
        let resumed = false
        try {
          yield s
          resumed = true
        } finally {
          if (!resumed) closeFlat(inner, d)
        }
      }
    }
  }
  // A copy of the first `n` items of internal list `w`, as a new Array.
  const prefix = (w, n) => {
    const out = []
    for (let i = 0; i < n; i++) createData(out, i, w[i])
    return out
  }
  // A return at the yield of a last partial chunk or window closes nothing.
  function* chunkGen(d, size) {
    yield
    for (;;) {
      const buf = []
      for (let n = 0; n < size; n++) {
        const r = stepIter(d)
        if (r.done) {
          if (n > 0) yield buf
          return
        }
        createData(buf, n, r.value)
      }
      let resumed = false
      try {
        yield buf
        resumed = true
      } finally {
        if (!resumed) closeNormal(d.it)
      }
    }
  }
  function* windowGen(d, size, partial) {
    yield
    const w = []
    for (;;) {
      let n = w.length
      const r = stepIter(d)
      if (r.done) {
        if (partial && n > 0 && n < size) yield prefix(w, n)
        return
      }
      const v = r.value
      if (n === size) {
        for (let i = 1; i < n; i++) w[i - 1] = w[i]
        n--
        w.length = n
      }
      createData(w, n, v)
      if (n + 1 < size) continue
      let resumed = false
      try {
        yield prefix(w, size)
        resumed = true
      } finally {
        if (!resumed) closeNormal(d.it)
      }
    }
  }
  // CreateAsyncFromSyncIterator (ECMA-262 27.1.6): awaits each value, and closes the sync
  // iterator when a value it yields rejects.
  const fromSync = (it) => {
    const next = it.next
    const settle = (r, close) => {
      if (r === null || (typeof r !== 'object' && typeof r !== 'function')) {
        throw new TypeError('iterator must return an object')
      }
      const done = Boolean(r.done)
      const unwrap = (value) => ({ value, done })
      const value = r.value
      const reject = (e) => {
        if (!done && close) closeIter(it)
        throw e
      }
      try {
        return performThen(promiseResolve(Promise, value), unwrap, reject)
      } catch (e) {
        reject(e)
      }
    }
    return {
      next(v) {
        try {
          return settle(arguments.length ? next.call(it, v) : next.call(it), true)
        } catch (e) {
          return Promise.reject(e)
        }
      },
      return(v) {
        try {
          const f = it.return
          if (f === undefined || f === null) return Promise.resolve({ value: v, done: true })
          return settle(arguments.length ? f.call(it, v) : f.call(it), false)
        } catch (e) {
          return Promise.reject(e)
        }
      },
      // A sync iterator without `throw` closes, and the call rejects (27.1.6.2.3).
      throw(v) {
        try {
          const f = it.throw
          if (f !== undefined && f !== null) return settle(f.call(it, v), true)
          const r = it.return
          if (r !== undefined && r !== null) {
            const result = r.call(it)
            if (result === null || (typeof result !== 'object' && typeof result !== 'function')) {
              throw new TypeError('iterator must return an object')
            }
          }
          throw new TypeError('throw is not a method')
        } catch (e) {
          return Promise.reject(e)
        }
      },
    }
  }
  // GetIterator(src, async) as a record of the iterator and its `next` method.
  const asyncIterOf = (src) => {
    const m = src[Symbol.asyncIterator]
    if (m !== undefined && m !== null) {
      const it = m.call(src)
      if (it === null || (typeof it !== 'object' && typeof it !== 'function')) throw new TypeError('not an object')
      return { it, next: it.next }
    }
    const sm = src[Symbol.iterator]
    if (typeof sm !== 'function') throw new TypeError('not a function')
    const it = sm.call(src)
    if (it === null || (typeof it !== 'object' && typeof it !== 'function')) throw new TypeError('not an object')
    const wrapped = fromSync(it)
    return { it: wrapped, next: wrapped.next }
  }
  // The loop of forEach, some, every, and find (27.1.4.6, 27.1.4.11, 27.1.4.2, and 27.1.4.3):
  // calls `f` on each value until `stop` decides a result, which closes the iterator.
  const consume = (o, f, stop, end) => {
    callableOrClose(o, f)
    const d = direct(o)
    for (let i = 0; ; i++) {
      const r = stepIter(d)
      if (r.done) return end
      const v = r.value
      const out = callOrClose(d, f, v, i)
      const result = stop(out, v)
      if (result === consume) continue
      closeNormal(o)
      return result
    }
  }
  // SetterThatIgnoresPrototypeProperties (27.1.4.1.1).
  const setIgnoringProto = (o, key, v) => {
    if (!isObj(o)) throw new TypeError('not an object')
    if (o === IteratorProto) throw new TypeError('Cannot assign to read only property')
    if (rDesc(o, key) === undefined) createData(o, key, v)
    else o[key] = v
  }
  const accessors = {
    get constructor() {
      return Iterator
    },
    set constructor(v) {
      setIgnoringProto(this, 'constructor', v)
    },
    get [Symbol.toStringTag]() {
      return 'Iterator'
    },
    set [Symbol.toStringTag](v) {
      setIgnoringProto(this, Symbol.toStringTag, v)
    },
  }
  for (const key of ['constructor', Symbol.toStringTag]) {
    const d = getDescriptor(accessors, key)
    const flags = { configurable: true, enumerable: false }
    defineProp(IteratorProto, key, { ...flags, get: d.get, set: d.set })
  }
  define(IteratorProto, {
    chunks(size) {
      const o = thisIter(this)
      const n = chunkingSize(o, size, 'chunkSize')
      return helper(chunkGen(direct(o), n), () => closeNormal(o))
    },
    drop(limit) {
      const o = thisIter(this)
      const n = helperLimit(o, limit)
      return helper(limitGen(direct(o), Infinity, n), () => closeNormal(o))
    },
    filter(f) {
      const o = thisIter(this)
      callableOrClose(o, f)
      return helper(mapGen(direct(o), f, true), () => closeNormal(o))
    },
    flatMap(f) {
      const o = thisIter(this)
      callableOrClose(o, f)
      return helper(flatMapGen(direct(o), f), () => closeNormal(o))
    },
    map(f) {
      const o = thisIter(this)
      callableOrClose(o, f)
      return helper(mapGen(direct(o), f, false), () => closeNormal(o))
    },
    take(limit) {
      const o = thisIter(this)
      const n = helperLimit(o, limit)
      return helper(limitGen(direct(o), n, 0), () => closeNormal(o))
    },
    windows(size, undersized = undefined) {
      const o = thisIter(this)
      const n = chunkingSize(o, size, 'windowSize')
      const known = undersized === 'only-full' || undersized === 'allow-partial'
      if (undersized !== undefined && !known) {
        closeQuiet(o)
        throw new TypeError('bad undersized option')
      }
      return helper(windowGen(direct(o), n, undersized === 'allow-partial'), () => closeNormal(o))
    },
    every(f) {
      return consume(thisIter(this), f, (out) => (out ? consume : false), true)
    },
    find(f) {
      return consume(thisIter(this), f, (out, v) => (out ? v : consume), undefined)
    },
    forEach(f) {
      return consume(thisIter(this), f, () => consume, undefined)
    },
    some(f) {
      return consume(thisIter(this), f, (out) => (out ? true : consume), false)
    },
    includes(search, skipped = undefined) {
      const o = thisIter(this)
      let toSkip = 0
      if (skipped !== undefined) {
        let error
        if (typeof skipped !== 'number') error = new TypeError('not a number')
        else if (skipped !== skipped || Math.trunc(skipped) !== skipped) {
          error = new TypeError('not an integral number')
        } else if (skipped < 0 || (skipped > 9007199254740991 && skipped !== Infinity)) {
          error = new RangeError('must be positive')
        }
        if (error !== undefined) {
          closeQuiet(o)
          throw error
        }
        toSkip = skipped
      }
      const d = direct(o)
      for (let i = 0; ; i++) {
        const r = stepIter(d)
        if (r.done) return false
        const v = r.value
        if (i < toSkip) continue
        if (v === search || (v !== v && search !== search)) {
          closeNormal(o)
          return true
        }
      }
    },
    join(separator) {
      const o = thisIter(this)
      let sep = ','
      if (separator !== undefined) {
        try {
          sep = `${separator}`
        } catch (e) {
          closeQuiet(o)
          throw e
        }
      }
      const d = direct(o)
      let out = ''
      for (let i = 0; ; i++) {
        const r = stepIter(d)
        if (r.done) return out
        const v = r.value
        if (i > 0) out += sep
        if (v !== undefined && v !== null) out += callOrClose(d, (x) => `${x}`, v, i)
      }
    },
    reduce(f, ...init) {
      const o = thisIter(this)
      callableOrClose(o, f)
      const d = direct(o)
      let acc = init[0]
      let i = 0
      if (init.length === 0) {
        const r = stepIter(d)
        if (r.done) throw new TypeError('empty iterator')
        acc = r.value
        i = 1
      }
      for (; ; i++) {
        const r = stepIter(d)
        if (r.done) return acc
        const v = r.value
        acc = callOrClose(d, (x, k) => f(acc, x, k), v, i)
      }
    },
    toArray() {
      const d = direct(thisIter(this))
      const out = []
      for (let i = 0; ; i++) {
        const r = stepIter(d)
        if (r.done) return out
        createData(out, i, r.value)
      }
    },
  })
  // %IteratorPrototype% [ %Symbol.dispose% ] (explicit-resource-management), which `define`
  // cannot name.
  defineProp(IteratorProto, Symbol.dispose, {
    value: {
      [Symbol.dispose]() {
        const m = this.return
        if (m !== undefined && m !== null) m.call(this)
      },
    }[Symbol.dispose],
    writable: true,
    configurable: true,
  })
  // Iterator.concat (iterator-sequencing) and Iterator.zip and zipKeyed (joint-iteration).
  // A return at a yield closes the active iterator. Its `return` must produce an object.
  function* concatGen(items) {
    yield
    let cur = null
    try {
      for (let i = 0; i < items.length; i++) {
        const it = items[i][0].call(items[i][1])
        if (!isObj(it)) throw new TypeError('not an object')
        const d = { it, next: it.next }
        for (;;) {
          const r = stepIter(d)
          if (r.done) break
          const v = r.value
          cur = it
          yield v
          cur = null
        }
      }
    } finally {
      if (cur !== null) closeNormal(cur)
    }
  }
  // IteratorCloseAll over a zip's open iterators, the last first. With `thrown` the closes
  // ignore their errors and `err` is thrown, and otherwise the first error is.
  const zipCloseAll = (z, thrown, err) => {
    for (let i = z.iters.length - 1; i >= 0; i--) {
      if (!z.open[i]) continue
      z.open[i] = false
      if (thrown) closeQuiet(z.iters[i])
      else {
        try {
          closeNormal(z.iters[i])
        } catch (e) {
          thrown = true
          err = e
        }
      }
    }
    if (thrown) throw err
  }
  // A zip step's value for iterator `i`: its next value, the padding once it is done in
  // longest mode, or `zipDone` when the zip ends.
  const zipDone = {}
  const zipValue = (z, i) => {
    let r
    try {
      r = stepIter({ it: z.iters[i], next: z.nexts[i] })
      if (!r.done) return r.value
    } catch (e) {
      z.open[i] = false
      zipCloseAll(z, true, e)
    }
    z.open[i] = false
    if (z.mode === 'shortest') {
      zipCloseAll(z, false)
      return zipDone
    }
    if (z.mode === 'strict') {
      const differ = () => new TypeError('iterators have different lengths')
      if (i !== 0) zipCloseAll(z, true, differ())
      for (let k = 1; k < z.iters.length; k++) {
        let rest
        try {
          rest = stepIter({ it: z.iters[k], next: z.nexts[k] }).done
        } catch (e) {
          z.open[k] = false
          zipCloseAll(z, true, e)
        }
        if (!rest) zipCloseAll(z, true, differ())
        z.open[k] = false
      }
      return zipDone
    }
    if (!z.open.includes(true)) return zipDone
    z.iters[i] = null
    return z.padding[i]
  }
  function* zipGen(z) {
    yield
    try {
      const n = z.iters.length
      if (n === 0) return
      for (;;) {
        const results = []
        for (let i = 0; i < n; i++) {
          const v = z.iters[i] === null ? z.padding[i] : zipValue(z, i)
          if (v === zipDone) return
          createData(results, i, v)
        }
        let out = results
        if (z.keys !== undefined) {
          out = Object.create(null)
          for (let i = 0; i < n; i++) createData(out, z.keys[i], results[i])
        }
        z.yielding = true
        yield out
        z.yielding = false
      }
    } finally {
      if (z.yielding) {
        z.yielding = false
        zipCloseAll(z, false)
      }
    }
  }
  // The options of Iterator.zip and zipKeyed: a zip record with no iterators yet.
  const zipOptions = (options) => {
    if (options !== undefined && !isObj(options)) throw new TypeError('options must be an object')
    const mode = options === undefined ? undefined : options.mode
    const z = { iters: [], keys: undefined, mode: 'shortest', nexts: [], open: [], padding: [] }
    z.yielding = false
    if (mode === 'longest' || mode === 'strict') z.mode = mode
    else if (mode !== undefined && mode !== 'shortest') throw new TypeError('invalid mode')
    z.paddingOption = undefined
    if (z.mode === 'longest') {
      z.paddingOption = options === undefined ? undefined : options.padding
      if (z.paddingOption !== undefined && !isObj(z.paddingOption)) {
        throw new TypeError('padding must be an object')
      }
    }
    return z
  }
  // Appends the iterator of `value` to the zip, or closes the zip's iterators and `outer`.
  const zipAdd = (z, value, outer) => {
    try {
      const d = flattenable(value)
      const n = z.iters.length
      createData(z.iters, n, d.it)
      createData(z.nexts, n, d.next)
      createData(z.open, n, true)
    } catch (e) {
      try {
        zipCloseAll(z, true, e)
      } finally {
        if (outer !== undefined) closeQuiet(outer)
      }
    }
  }
  // Iterator.zip's padding in longest mode, from the padding option's iterator.
  const zipPadding = (z) => {
    const n = z.iters.length
    if (z.paddingOption === undefined) {
      for (let i = 0; i < n; i++) createData(z.padding, i, undefined)
      return
    }
    // GetIterator: the padding must be iterable, even for no iterators.
    let d
    try {
      const m = z.paddingOption[Symbol.iterator]
      if (typeof m !== 'function') throw new TypeError('padding is not iterable')
      d = direct(m.call(z.paddingOption))
    } catch (e) {
      zipCloseAll(z, true, e)
    }
    let using = true
    for (let i = 0; i < n; i++) {
      let v
      if (using) {
        try {
          const r = stepIter(d)
          if (r.done) using = false
          else v = r.value
        } catch (e) {
          zipCloseAll(z, true, e)
        }
      }
      createData(z.padding, i, v)
    }
    if (!using) return
    try {
      closeNormal(d.it)
    } catch (e) {
      zipCloseAll(z, true, e)
    }
  }
  // %WrapForValidIteratorPrototype% (27.1.3.2.2.1): Iterator.from's wrapper of an iterator
  // that does not inherit from Iterator.prototype.
  const getWrapper = WeakMap.prototype.get.bind(cluster.wrappers)
  const setWrapper = WeakMap.prototype.set.bind(cluster.wrappers)
  const wrapProto = Object.create(IteratorProto)
  const wrapped = (o) => {
    const d = getWrapper(o)
    if (d === undefined) throw new TypeError('not a wrapped iterator')
    return d
  }
  define(wrapProto, {
    next() {
      const d = wrapped(this)
      return d.next.call(d.it)
    },
    return() {
      const d = wrapped(this)
      const m = d.it.return
      if (m === undefined || m === null) return { value: undefined, done: true }
      return m.call(d.it)
    },
  })
  define(Iterator, {
    from(o) {
      const d = typeof o === 'string' ? direct(o[Symbol.iterator]()) : flattenable(o)
      if (IteratorProto.isPrototypeOf(d.it)) return d.it
      const result = Object.create(wrapProto)
      setWrapper(result, d)
      return result
    },
    concat(...items) {
      const pairs = []
      for (let i = 0; i < items.length; i++) {
        const item = items[i]
        if (!isObj(item)) throw new TypeError('not an object')
        const m = item[Symbol.iterator]
        if (typeof m !== 'function') throw new TypeError('not a function')
        createData(pairs, i, [m, item])
      }
      return helper(concatGen(pairs), () => {})
    },
    zip(iterables, options = undefined) {
      if (!isObj(iterables)) throw new TypeError('not an object')
      const z = zipOptions(options)
      const m = iterables[Symbol.iterator]
      if (typeof m !== 'function') throw new TypeError('not a function')
      const input = direct(m.call(iterables))
      for (;;) {
        let r
        try {
          r = stepIter(input)
          if (r.done) break
          r = r.value
        } catch (e) {
          zipCloseAll(z, true, e)
        }
        zipAdd(z, r, input.it)
      }
      if (z.mode === 'longest') zipPadding(z)
      return helper(zipGen(z), () => zipCloseAll(z, false))
    },
    zipKeyed(iterables, options = undefined) {
      if (!isObj(iterables)) throw new TypeError('not an object')
      const z = zipOptions(options)
      z.keys = []
      const keys = rOwnKeys(iterables)
      for (let k = 0; k < keys.length; k++) {
        const key = keys[k]
        let value
        try {
          const d = rDesc(iterables, key)
          if (d !== undefined && d.enumerable) value = iterables[key]
        } catch (e) {
          zipCloseAll(z, true, e)
        }
        if (value === undefined) continue
        zipAdd(z, value, undefined)
        createData(z.keys, z.keys.length, key)
      }
      if (z.mode === 'longest') {
        for (let i = 0; i < z.iters.length; i++) {
          let v
          try {
            if (z.paddingOption !== undefined) v = z.paddingOption[z.keys[i]]
          } catch (e) {
            zipCloseAll(z, true, e)
          }
          createData(z.padding, i, v)
        }
      }
      return helper(zipGen(z), () => zipCloseAll(z, false))
    },
  })
  // Async generators. The engine runs an async generator's body as a generator that yields a
  // marker for each `await` and each `yield*`, and these methods drive it: each call queues a
  // request, and the head request resumes the body until it yields a value, returns, or
  // throws. A yielded value and a returned value are awaited before the request settles, as
  // ECMA-262's AsyncGeneratorYield and AsyncGeneratorStart await them.
  const asyncGenProto = Object.getPrototypeOf((async function* () {}).prototype)
  const asyncIterProto = Object.getPrototypeOf(asyncGenProto)
  const genThrow = genProto.throw
  const markProto = Object.create(null)
  const marked = (v, kind) => {
    const m = Object.create(markProto)
    m.kind = kind
    m.v = v
    return m
  }
  // Decorators (TC39 2023-11). Collect receiver and decorator pairs in source order,
  // then apply them in reverse. Flags:
  // the kind in bits 0 to 2 (0 class, 1 method, 2 getter, 3 setter, 4 accessor, 5 field), 8
  // static, 16 private.
  const decKinds = ['class', 'method', 'getter', 'setter', 'accessor', 'field']
  const decAccess = (kind, key) => {
    const access = {}
    const check = (o) => {
      if (o === null || (typeof o !== 'object' && typeof o !== 'function')) throw new TypeError('not an object')
    }
    if (kind !== 3) access.get = (o) => (check(o), o[key])
    if (kind >= 3) access.set = (o, v) => { check(o); o[key] = v }
    access.has = (o) => (check(o), key in o)
    return access
  }
  const decPrivateAccess = (kind, fns) => {
    const access = {}
    if (kind !== 3) access.get = fns[0]
    if (kind >= 3) access.set = fns[1]
    access.has = fns[2]
    return access
  }
  const decContext = (flags, name, access, metadata, adder) => {
    const kind = flags & 7
    const ctx = { kind: decKinds[kind] }
    if (kind !== 0) {
      ctx.access = access
      ctx.static = (flags & 8) !== 0
      ctx.private = (flags & 16) !== 0
    }
    ctx.name = name
    ctx.addInitializer = function addInitializer(f) {
      if (adder.done) throw new TypeError('addInitializer() called after the decoration')
      if (typeof f !== 'function') throw new TypeError('initializer must be a function')
      adder.extras[adder.extras.length] = f
    }
    ctx.metadata = metadata
    return ctx
  }
  const decFn = (o, name) => {
    const f = o[name]
    if (f !== undefined && typeof f !== 'function') {
      throw new TypeError("accessor decorator: '" + name + "' must be a function")
    }
    return f
  }
  // Whether `target[key]` still holds the element's own function. A later element with the
  // same key replaces it, and the later definition wins.
  const decOwn = (target, key, kind, value) => {
    const desc = Object.getOwnPropertyDescriptor(target, key)
    if (desc === undefined) return false
    if (kind === 1) return desc.value === value
    if (kind === 3) return desc.set === value
    return desc.get === value
  }
  // Replaces each half of a public auto-accessor that still holds its own function, so a
  // later getter or setter with the same key keeps its half.
  const decHalves = (target, key, value, get, set) => {
    const desc = Object.getOwnPropertyDescriptor(target, key)
    if (desc === undefined) return
    const halves = {}
    if (desc.get === value[0]) halves.get = get
    if (desc.set === value[1]) halves.set = set
    Object.defineProperty(target, key, halves)
  }
  const decCall = (decs, i, arg, ctx, adder) => {
    try {
      // A decorator is a function, called without reading its own `call` property.
      const f = decs[2 * i + 1]
      callable(f)
      return nativeApply.call(f, decs[2 * i], [arg, ctx])
    } finally {
      adder.done = true
    }
  }
  // Applies a list and returns what the compiler stores: a class, a private element's new
  // value, or a field's or auto-accessor's record.
  const decApply = (args) => {
    const target = args[0]
    const key = args[1]
    const value = args[2]
    const decs = args[3]
    const state = args[4]
    const flags = args[5]
    const kind = flags & 7
    const isPrivate = (flags & 16) !== 0
    let name = key
    let cur
    let curSet
    if (kind === 0) {
      cur = target
      if (typeof key !== 'string') {
        name = target.name
        if (typeof name !== 'string') name = ''
      }
    } else {
      if (typeof key === 'number') name = String(key)
      // The compiler passes each element's own function, which a later element with the
      // same key may have replaced on `target`.
      cur = kind === 4 ? value[0] : value
      curSet = kind === 4 ? value[1] : undefined
    }
    const rec = kind >= 4 ? { inits: [], extras: [], getter: undefined, setter: undefined } : undefined
    const extras = (() => {
      if (rec !== undefined) return rec.extras
      if (kind === 0) return state.classExtras
      return (flags & 8) !== 0 ? state.staticExtras : state.instanceExtras
    })()
    for (let i = decs === undefined ? 0 : decs.length / 2; i > 0; ) {
      i -= 1
      const adder = { done: false, extras }
      // Each decorator gets its own access object, so one cannot change another's.
      const access = (() => {
        if (kind === 0) return undefined
        return isPrivate ? decPrivateAccess(kind, target) : decAccess(kind, key)
      })()
      const ctx = decContext(flags, name, access, state.metadata, adder)
      const ret = decCall(decs, i, kind === 4 ? { get: cur, set: curSet } : cur, ctx, adder)
      if (kind === 4) {
        if (ret !== null && (typeof ret === 'object' || typeof ret === 'function')) {
          const g = decFn(ret, 'get')
          const s = decFn(ret, 'set')
          const init = decFn(ret, 'init')
          if (g !== undefined) cur = g
          if (s !== undefined) curSet = s
          if (init !== undefined) rec.inits[rec.inits.length] = init
        } else if (ret !== undefined) {
          throw new TypeError('accessor decorator must return an object or undefined')
        }
        continue
      }
      if (ret !== undefined && typeof ret !== 'function') {
        throw new TypeError(decKinds[kind] + ' decorator must return a function or undefined')
      }
      if (ret === undefined) continue
      if (kind === 5) rec.inits[rec.inits.length] = ret
      else cur = ret
    }
    if (kind === 0) {
      Object.defineProperty(cur, Symbol.metadata, { configurable: true, enumerable: true, value: state.metadata, writable: true })
      return cur
    }
    if (kind === 5) return rec
    if (kind === 4) {
      if (!isPrivate) decHalves(target, key, value, cur, curSet)
      rec.getter = cur
      rec.setter = curSet
      return rec
    }
    if (isPrivate || !decOwn(target, key, kind, value)) return cur
    const desc = kind === 1 ? { value: cur } : kind === 2 ? { get: cur } : { set: cur }
    Object.defineProperty(target, key, desc)
    return undefined
  }
  I.register({
    // The decoration state of class `args[0]`, whose metadata inherits from its parent's.
    decStart: function decStart(args) {
      const cls = args[0]
      const derived = args[1]
      let parent = null
      if (derived) {
        const sup = Object.getPrototypeOf(cls)
        const isObj = sup !== null && (typeof sup === 'object' || typeof sup === 'function')
        if (isObj) {
          if (sup !== Function.prototype) {
            parent = sup[Symbol.metadata]
            if (parent === undefined) parent = null
            else if (parent !== null && typeof parent !== 'object' && typeof parent !== 'function') {
              throw new TypeError('invalid parent class metadata')
            }
          }
        }
      }
      return { metadata: Object.create(parent), staticExtras: [], instanceExtras: [], classExtras: [] }
    },
    decApply: function decApply2(args) {
      return decApply(args)
    },
    // A decorated field's initializers on its value, the first decorator's last.
    decInits: function decInits(args) {
      const rec = args[1]
      const self = args[2]
      let v = args[0]
      for (let i = rec.inits.length; i > 0; ) {
        i -= 1
        v = rec.inits[i].call(self, v)
      }
      return v
    },
    // The extra initializers in list `args[2]` of `args[1]` on `args[0]`, in the order they
    // were added.
    decExtras: function decExtras(args) {
      const self = args[0]
      const list = args[1][args[2]]
      for (let i = 0; i < list.length; i++) list[i].call(self)
      return undefined
    },
  })
  I.register({
    awaitMark: function awaitMark(v) {
      return marked(v, 'await')
    },
    delegateMark: function delegateMark(v) {
      return marked(asyncIterOf(v), 'delegate')
    },
  })
  const asyncSettle = (st, ok, value) => {
    const req = st.queue.shift()
    if (ok) req.resolve(value)
    else req.reject(value)
    st.running = false
    asyncDrain(st)
  }
  const asyncResume = (st, kind, v) => {
    let r
    try {
      if (kind === 'next') r = genNext.call(st.gen, v)
      else if (kind === 'throw') r = genThrow.call(st.gen, v)
      else r = genReturn.call(st.gen, v)
    } catch (e) {
      asyncSettle(st, false, e)
      return
    }
    const x = r.value
    if (r.done) {
      asyncSettle(st, true, { value: x, done: true })
    } else if (x !== null && typeof x === 'object' && Object.getPrototypeOf(x) === markProto) {
      if (x.kind === 'await') {
        Promise.resolve(x.v).then((value) => asyncResume(st, 'next', value), (e) => asyncResume(st, 'throw', e))
      } else {
        st.inner = x.v
        asyncInner(st, 'next', undefined)
      }
    } else {
      Promise.resolve(x).then((value) => asyncSettle(st, true, { value, done: false }), (e) => asyncResume(st, 'throw', e))
    }
  }
  // One request of `yield*`: forwards it to the inner async iterator, and resumes the body
  // with the inner iterator's return value once it is done.
  const asyncInner = (st, kind, v) => {
    const rec = st.inner
    const it = rec.it
    let p
    try {
      if (kind === 'next') p = rec.next.call(it, v)
      else {
        const f = it[kind]
        if (f === undefined || f === null) {
          st.inner = null
          if (kind === 'return') {
            return performThen(Promise.resolve(v),
              (value) => asyncResume(st, 'return', value),
              (e) => asyncResume(st, 'throw', e))
          }
          closeIter(it)
          return asyncResume(st, 'throw', new TypeError('throw is not a method'))
        }
        p = f.call(it, v)
      }
    } catch (e) {
      st.inner = null
      return asyncResume(st, 'throw', e)
    }
    Promise.resolve(p).then(
      (r) => {
        // Reading `done` or `value` may throw, which the body receives (27.6.3.8 yield*).
        let done, value
        try {
          if (r === null || (typeof r !== 'object' && typeof r !== 'function')) {
            throw new TypeError('iterator must return an object')
          }
          done = Boolean(r.done)
          value = r.value
        } catch (e) {
          st.inner = null
          return asyncResume(st, 'throw', e)
        }
        if (!done) return asyncSettle(st, true, { value, done: false })
        st.inner = null
        asyncResume(st, kind === 'return' ? 'return' : 'next', value)
      },
      (e) => {
        st.inner = null
        asyncResume(st, 'throw', e)
      },
    )
  }
  const asyncDrain = (st) => {
    if (st.running || st.queue.length === 0) return
    st.running = true
    const req = st.queue[0]
    // A return that resumes `yield*` awaits its value before it reaches the inner iterator,
    // and a rejection arrives as a throw (AsyncGeneratorUnwrapYieldResumption, 27.6.3.7).
    if (req.kind === 'return') {
      const resume = st.inner !== null ? asyncInner : asyncResume
      const forward = (kind) => (w) => resume(st, kind, w)
      try {
        performThen(Promise.resolve(req.v), forward('return'), forward('throw'))
      } catch (e) {
        resume(st, 'throw', e)
      }
    } else if (st.inner !== null) asyncInner(st, req.kind, req.v)
    else asyncResume(st, req.kind, req.v)
  }
  const asyncRequest = (gen, kind, v) => {
    if (!asyncGenProto.isPrototypeOf(gen) || genProto.isPrototypeOf(gen)) {
      return Promise.reject(new TypeError('not an AsyncGenerator object'))
    }
    // The generator holds its own record, so the record dies with it.
    let st = I.asyncState(gen)
    if (st === null) return Promise.reject(new TypeError('not an AsyncGenerator object'))
    if (st === undefined) st = I.asyncState(gen, { gen, inner: null, queue: [], running: false })
    return new Promise((resolve, reject) => {
      st.queue.push({ kind, reject, resolve, v })
      asyncDrain(st)
    })
  }
  // Move `constructor` after these methods to preserve key enumeration order.
  const asyncGenCtor = Object.getOwnPropertyDescriptor(asyncGenProto, 'constructor')
  delete asyncGenProto.constructor
  define(asyncGenProto, {
    next(v) {
      return asyncRequest(this, 'next', v)
    },
    return(v) {
      return asyncRequest(this, 'return', v)
    },
    throw(v) {
      return asyncRequest(this, 'throw', v)
    },
  })
  Object.defineProperty(asyncGenProto, 'constructor', asyncGenCtor)
  Object.defineProperty(asyncIterProto, Symbol.asyncDispose, {
    value: {
      async [Symbol.asyncDispose]() {
        const close = this.return
        if (close !== undefined && close !== null) await nativeApply.call(close, this, [])
      },
    }[Symbol.asyncDispose],
    writable: true,
    configurable: true,
  })
  Object.defineProperty(asyncIterProto, Symbol.asyncIterator, {
    value: {
      [Symbol.asyncIterator]() {
        return this
      },
    }[Symbol.asyncIterator],
    writable: true,
    configurable: true,
  })
  // DisposableStack and AsyncDisposableStack (Explicit Resource Management 12.3 and 12.4).
  // Each stack owns a private record. It holds `disposed` and the registered resources, each
  // a value and the method that disposes of it, in the order the stack took them.
  const NativeSuppressedError = SuppressedError
  const NativeDisposableStack = DisposableStack
  const NativeAsyncDisposableStack = AsyncDisposableStack
  const openStack = (o, async) => {
    const st = I.disposable(o, async)
    if (st.disposed) {
      throw new ReferenceError((async ? 'AsyncDisposableStack' : 'DisposableStack') + ' has been disposed')
    }
    return st
  }
  // GetDisposeMethod: an async stack falls back to `Symbol.dispose`, whose result it ignores.
  const disposeMethod = (v, async) => {
    if (async) {
      const m = v[Symbol.asyncDispose]
      if (m !== undefined && m !== null) {
        if (typeof m !== 'function') throw new TypeError('property is not a function')
        return m
      }
    }
    const m = v[Symbol.dispose]
    if (typeof m !== 'function') throw new TypeError('property is not a function')
    if (!async) return m
    return function () {
      nativeApply.call(m, this, [])
    }
  }
  const addResource = (list, v, async) => {
    if (v === null || v === undefined) {
      if (async) list.push([undefined, undefined])
      return v
    }
    if (!isObj(v)) throw new TypeError('not an object')
    list.push([v, disposeMethod(v, async), async])
    return v
  }
  const suppress = (error, e, failed) => (failed ? new NativeSuppressedError(e, error) : e)
  const takeResources = (st) => {
    st.disposed = true
    const list = st.list
    st.list = []
    return list
  }
  const stackMethods = (async, Stack) => ({
    adopt(value, onDispose) {
      const st = openStack(this, async)
      callable(onDispose)
      st.list.push([undefined, () => onDispose(value), async])
      return value
    },
    defer(onDispose) {
      const st = openStack(this, async)
      callable(onDispose)
      st.list.push([undefined, onDispose, async])
    },
    move() {
      const st = openStack(this, async)
      const next = new Stack()
      I.disposable(next, async).list = takeResources(st)
      return next
    },
    use(value) {
      return addResource(openStack(this, async).list, value, async)
    },
  })
  const disposedGetter = (async) =>
    Object.getOwnPropertyDescriptor(
      {
        get disposed() {
          return I.disposable(this, async).disposed
        },
      },
      'disposed',
    )
  const syncStack = NativeDisposableStack.prototype
  const asyncStack = NativeAsyncDisposableStack.prototype
  const syncDispose = {
    dispose() {
      const st = I.disposable(this, false)
      if (!st.disposed) disposeList(takeResources(st))
    },
  }.dispose
  const asyncDispose = {
    disposeAsync() {
      let st
      try {
        st = I.disposable(this, true)
      } catch (e) {
        return Promise.reject(e)
      }
      if (st.disposed) return Promise.resolve()
      return disposeListAsync(takeResources(st))
    },
  }.disposeAsync
  const stackDefine = (proto, async, disposer, symbol) => {
    const methods = stackMethods(async, async ? NativeAsyncDisposableStack : NativeDisposableStack)
    const ctor = Object.getOwnPropertyDescriptor(proto, 'constructor')
    delete proto.constructor
    define(proto, { adopt: methods.adopt, defer: methods.defer })
    define(proto, { [disposer.name]: disposer })
    define(proto, { move: methods.move, use: methods.use })
    const descriptor = disposedGetter(async)
    descriptor.enumerable = false
    Object.defineProperty(proto, 'disposed', descriptor)
    Object.defineProperty(proto, 'constructor', ctor)
    Object.defineProperty(proto, symbol, { value: disposer, writable: true, configurable: true })
  }
  // The resources of `using` and `await using` declarations (src/compiler.zig `usingRest`).
  // `usingDispose` takes the completion of the finally block around them: kind 1 is a throw of
  // `value`, which a disposal error suppresses, and which the block rethrows otherwise.
  const disposeList = (list, value, kind) => {
    let error = value
    let failed = kind === 1
    let threw = false
    for (let i = list.length - 1; i >= 0; i--) {
      try {
        if (list[i][1] !== undefined) nativeApply.call(list[i][1], list[i][0], [])
      } catch (e) {
        error = suppress(error, e, failed)
        failed = true
        threw = true
      }
    }
    if (threw) throw error
  }
  const disposeListAsync = async (list, value, kind) => {
    let error = value
    let failed = kind === 1
    let threw = false
    let needsAwait = false
    let awaited = false
    for (let i = list.length - 1; i >= 0; i--) {
      const entry = list[i]
      if (entry[1] === undefined) {
        needsAwait = true
        continue
      }
      if (!entry[2] && needsAwait && !awaited) {
        await undefined
        needsAwait = false
      }
      try {
        const result = nativeApply.call(entry[1], entry[0], [])
        if (entry[2]) {
          awaited = true
          await result
        }
      } catch (e) {
        error = suppress(error, e, failed)
        failed = true
        threw = true
      }
    }
    if (needsAwait && !awaited) await undefined
    if (threw) throw error
  }
  I.register({
    usingAdd: addResource,
    usingDispose: disposeList,
    // One resource after a normal completion returns its method's result for the caller's
    // single `await`, so the block takes the one tick that ECMA-262's Await takes.
    usingDisposeAsync: function usingDisposeAsync(list, value, kind) {
      if (list.length === 1 && kind !== 1) {
        return list[0][1] === undefined ? undefined : nativeApply.call(list[0][1], list[0][0], [])
      }
      return disposeListAsync(list, value, kind)
    },
  })
  stackDefine(syncStack, false, syncDispose, Symbol.dispose)
  stackDefine(asyncStack, true, asyncDispose, Symbol.asyncDispose)
  const setSize = getDescriptor(Set.prototype, 'size').get
  const { add: setAdd, delete: setDelete, has: setHas, values: setValues } = Set.prototype
  // Check the receiver first. GetSetRecord reads each method once and may mutate the set.
  const setRecord = (receiver, other) => {
    setSize.call(receiver)
    if (other != null) requireTarget(other)
    const raw = other.size
    if (raw === undefined) throw new TypeError('.size is undefined')
    const size = Math.trunc(+raw)
    if (size !== size) throw new TypeError('.size is not a legal size')
    if (size < 0) throw new RangeError('.size is not a legal size')
    const has = other.has
    if (typeof has !== 'function') throw new TypeError('.has is not a function')
    const keys = other.keys
    if (typeof keys !== 'function') throw new TypeError('.keys is not a function')
    return { size, has, keys }
  }
  const copySet = (source) => {
    const out = new NativeSet()
    for (const k of setValues.call(source)) setAdd.call(out, k)
    return out
  }
  const keysOf = (other, record) => direct(nativeApply.call(record.keys, other, []))
  const checkKeys = (receiver, d, expected) => {
    for (let r = stepIter(d); !r.done; r = stepIter(d)) {
      if (setHas.call(receiver, r.value) !== expected) {
        closeNormal(d.it)
        return false
      }
    }
    return true
  }
  define(Set.prototype, {
    union(other) {
      const d = keysOf(other, setRecord(this, other))
      const out = copySet(this)
      for (let r = stepIter(d); !r.done; r = stepIter(d)) setAdd.call(out, r.value)
      return out
    },
    intersection(other) {
      const rec = setRecord(this, other)
      const out = new NativeSet()
      if (setSize.call(this) <= rec.size) {
        for (const k of setValues.call(this)) {
          if (nativeApply.call(rec.has, other, [k])) setAdd.call(out, k)
        }
      } else {
        const d = keysOf(other, rec)
        for (let r = stepIter(d); !r.done; r = stepIter(d)) {
          const k = r.value
          if (setHas.call(this, k)) setAdd.call(out, k)
        }
      }
      return out
    },
    difference(other) {
      const rec = setRecord(this, other)
      const out = copySet(this)
      if (setSize.call(this) <= rec.size) {
        for (const k of setValues.call(out)) {
          if (nativeApply.call(rec.has, other, [k])) setDelete.call(out, k)
        }
      } else {
        const d = keysOf(other, rec)
        for (let r = stepIter(d); !r.done; r = stepIter(d)) setDelete.call(out, r.value)
      }
      return out
    },
    symmetricDifference(other) {
      const d = keysOf(other, setRecord(this, other))
      const out = copySet(this)
      for (let r = stepIter(d); !r.done; r = stepIter(d)) {
        const k = r.value
        if (setHas.call(this, k)) setDelete.call(out, k)
        else setAdd.call(out, k)
      }
      return out
    },
    isSubsetOf(other) {
      const rec = setRecord(this, other)
      if (setSize.call(this) > rec.size) return false
      for (const k of setValues.call(this)) if (!nativeApply.call(rec.has, other, [k])) return false
      return true
    },
    isSupersetOf(other) {
      const rec = setRecord(this, other)
      if (setSize.call(this) < rec.size) return false
      return checkKeys(this, keysOf(other, rec), true)
    },
    isDisjointFrom(other) {
      const rec = setRecord(this, other)
      if (setSize.call(this) > rec.size) return checkKeys(this, keysOf(other, rec), false)
      for (const k of setValues.call(this)) if (nativeApply.call(rec.has, other, [k])) return false
      return true
    },
  })
  define(RegExp, {
    escape(s) {
      if (typeof s !== 'string') throw new TypeError('not a string')
      let out = ''
      for (let i = 0; i < s.length; i++) {
        const c = s[i]
        const code = s.charCodeAt(i)
        // A surrogate pair is one code point and stays, and a lone surrogate is escaped
        // (ECMA-262 22.2.5.1.1).
        if (code >= 0xd800 && code <= 0xdbff && i + 1 < s.length) {
          const low = s.charCodeAt(i + 1)
          if (low >= 0xdc00 && low <= 0xdfff) {
            out += c + s[++i]
            continue
          }
        }
        if (code >= 0xd800 && code <= 0xdfff) out += '\\u' + code.toString(16)
        else if (i === 0 && /[0-9A-Za-z]/.test(c)) out += '\\x' + code.toString(16)
        else if ('^$\\.*+?()[]{}|/'.includes(c)) out += '\\' + c
        else if ('\t\n\v\f\r'.includes(c)) out += '\\' + 'tnvfr'['\t\n\v\f\r'.indexOf(c)]
        else if (',-=<>#&!%:;@~\'`"'.includes(c) || /\s/.test(c)) {
          out += code < 256 ? '\\x' + code.toString(16).padStart(2, '0') : '\\u' + code.toString(16).padStart(4, '0')
        } else out += c
      }
      return out
    },
  })
  const arrayFrom = Array.from
  I.register({
    Function(...args) {
      for (let i = 0; i < args.length; i++) args[i] = `${args[i]}`
      return Function(...args)
    },
    Error(message, options) {
      const e = new Error(message === undefined ? undefined : `${message}`)
      if (isObj(options) && 'cause' in options) {
        defineProp(e, 'cause', { value: options.cause, writable: true, configurable: true })
      }
      return e
    },
    // Array.from (ECMA-262 23.1.2.1): a constructor receiver, such as a subclass, builds the
    // result, and each element is created rather than assigned.
    from(src, f, self) {
      if (f !== undefined) callable(f)
      const C = this
      if (src === null || src === undefined) throw new TypeError(`cannot read property 'Symbol.iterator' of ${src}`)
      const method = src[Symbol.iterator]
      if (method !== undefined && method !== null) {
        callable(method)
        const out = isConstructor(C) ? new C() : []
        let k = 0
        const iterable = { [Symbol.iterator]() { return nativeApply.call(method, src, []) } }
        for (const v of iterable) {
          createData(out, k, f === undefined ? v : f.call(self, v, k))
          k++
        }
        out.length = k
        return out
      }
      const o = Object(src)
      const n = toLength(o.length)
      const out = isConstructor(C) ? new C(n) : new Array(n)
      for (let k = 0; k < n; k++) createData(out, k, f === undefined ? o[k] : f.call(self, o[k], k))
      out.length = n
      return out
    },
    // Array.of (ECMA-262 23.1.2.3) with a constructor receiver other than Array.
    arrayOf: function of(...items) {
      const C = this
      const n = items.length
      const out = isConstructor(C) ? new C(n) : new Array(n)
      for (let k = 0; k < n; k++) createData(out, k, items[k])
      out.length = n
      return out
    },
    // `for await` (src/compiler.zig, forAwait): the iterator record, one step, and the
    // close. `asyncReturn` returns the record itself when the iterator has no `return`.
    asyncIter: function asyncIter(src) {
      return asyncIterOf(src)
    },
    asyncNext: function asyncNext(rec) {
      return promiseResolve(Promise, rec.next.call(rec.it))
    },
    asyncReturn: function asyncReturn(rec) {
      const f = rec.it.return
      if (f === undefined || f === null) return rec
      return f.call(rec.it)
    },
    template: function template(cooked, raw) {
      Object.defineProperty(cooked, 'raw', { value: Object.freeze(raw) })
      return Object.freeze(cooked)
    },
    spread: function spread(list, src) {
      for (const v of src) list[list.length] = v
      return list
    },
    AggregateError(errors, ...rest) {
      // The message converts before the errors iterate (ECMA-262 20.5.7.1.1).
      if (rest.length > 0 && rest[0] !== undefined) rest[0] = `${rest[0]}`
      const rec = direct(errors[Symbol.iterator]())
      const list = []
      for (;;) {
        const result = stepIter(rec)
        if (result.done) break
        createData(list, list.length, result.value)
      }
      return new NativeAggregateError(list, ...rest)
    },
    fromEntries(src) {
      const out = {}
      for (const entry of src) {
        requireTarget(entry)
        const k = entry[0]
        const v = entry[1]
        createData(out, keyOf(k), v)
      }
      return out
    },
    dateFromObject(v) {
      return new Date(primitive(v, 'default'))
    },
    dateJSON() {
      const o = toObj(this)
      const v = primitive(o, 'number')
      if (typeof v === 'number' && !Number.isFinite(v)) return null
      return o.toISOString()
    },
    join(sep) {
      if (this === undefined || this === null) throw new TypeError('cannot convert to object')
      const o = Object(this)
      const n = toLength(o.length)
      const s = sep === undefined ? ',' : nativeString(sep)
      let out = ''
      for (let i = 0; i < n; i++) {
        const v = o[i]
        if (i > 0) out += s
        if (v !== undefined && v !== null) out += nativeString(primitive(v, 'string'))
      }
      return out
    },
    // `Error.prototype.toString` when a getter yields the name or the message.
    toString() {
      const n = this.name
      const m = this.message
      const name = n === undefined ? 'Error' : nativeString(primitive(n, 'string'))
      const msg = m === undefined ? '' : nativeString(primitive(m, 'string'))
      if (name === '') return msg
      if (msg === '') return name
      return name + ': ' + msg
    },
    stringObject(v) {
      return new nativeString(primitive(v, 'string'))
    },
    str: function str(v) {
      const p = primitive(v, 'string')
      if (typeof p === 'symbol') throw new TypeError('cannot convert symbol to string')
      return nativeString(p)
    },
    add: function add(a, b) {
      return primitive(a, 'default') + primitive(b, 'default')
    },
    // An operator whose operand converts through JavaScript (`vm.needsJs`).
    binary: function binary(op, a, b) {
      if (op === 'eq' || op === 'ne') {
        // null and undefined equal only each other, and convert nothing.
        if (a === null || a === undefined || b === null || b === undefined) {
          const same = (a === null || a === undefined) && (b === null || b === undefined)
          return op === 'eq' ? same : !same
        }
        const bothObjects = isObj(a) && isObj(b)
        const x = bothObjects ? a : primitive(a, 'default')
        const y = bothObjects ? b : primitive(b, 'default')
        return op === 'eq' ? x == y : x != y
      }
      // Numeric operators finish ToNumeric on the left before converting the right.
      const left = primitive(a, 'number')
      const compare = op === 'lt' || op === 'gt' || op === 'le' || op === 'ge'
      const x = compare || typeof left === 'bigint' ? left : +left
      const y = primitive(b, 'number')
      switch (op) {
        case 'sub': return x - y
        case 'mul': return x * y
        case 'div': return x / y
        case 'mod': return x % y
        case 'pow': return x ** y
        case 'band': return x & y
        case 'bor': return x | y
        case 'bxor': return x ^ y
        case 'shl': return x << y
        case 'sar': return x >> y
        case 'shr': return x >>> y
        case 'lt': return x < y
        case 'gt': return x > y
        case 'le': return x <= y
        default: return x >= y
      }
    },
    unary: function unary(op, v) {
      const p = primitive(v, 'number')
      if (op === 'plus') return +p
      // ToNumeric keeps a BigInt, which the operators below take as it is.
      let x = typeof p === 'bigint' ? p : +p
      if (op === 'neg') return -x
      if (op === 'inc') return ++x
      if (op === 'dec') return --x
      if (op === 'bnot') return ~x
      return x
    },
    BigInt(v) {
      return nativeBigInt(primitive(v, 'number'))
    },
    asIntN(bits, v) {
      const n = primitive(bits, 'number')
      return nativeAsIntN(n, primitive(v, 'number'))
    },
    asUintN(bits, v) {
      const n = primitive(bits, 'number')
      return nativeAsUintN(n, primitive(v, 'number'))
    },
    Number(v) {
      return nativeNumber(primitive(v, 'number'))
    },
    copyProps: function copyProps(target, source) {
      return copyData(target, source, [])
    },
    // NewPromiseResolveThenableJob (ECMA-262 27.2.2.2) for a `then` behind a getter or proxy.
    // A job's handler that only the call path can run, such as a bound function.
    applyHandler: function applyHandler(f, self, ...rest) {
      return nativeApply.call(f, self, rest)
    },
    // A thenable whose `then` resolve already read passes it as `known`, which is called once.
    thenableJob: function thenableJob(v, resolve, reject, p, known) {
      let then = known
      if (then === undefined) {
        try {
          then = v.then
        } catch (e) {
          reject(e)
          return
        }
      }
      if (typeof then !== 'function') {
        I.resolveThen(p, v, then, false)
        return
      }
      try {
        nativeApply.call(then, v, [resolve, reject])
      } catch (e) {
        reject(e)
      }
    },
    objectRest: function objectRest(source, excluded) {
      return copyData({}, source, excluded.map(keyOf))
    },
    assign(target, ...sources) {
      if (target === null || target === undefined) throw new TypeError('not an object')
      target = Object(target)
      for (const s of sources) {
        if (s === null || s === undefined) continue
        for (const k of rOwnKeys(s)) {
          const d = getDescriptor(s, k)
          if (d !== undefined && d.enumerable) target[k] = s[k]
        }
      }
      return target
    },
    values(o) {
      return enumerableProperties(o, 'values')
    },
    entries(o) {
      return enumerableProperties(o, 'entries')
    },
  })

  // Typed arrays: the callback methods, `from` and `of`, and the slow paths of the natives in
  // src/typed.zig, which convert their arguments here and call the native again.
  const TA = Object.getPrototypeOf(Int8Array)
  const TAP = TA.prototype
  const typedLength = I.typedLength
  const typedKind = I.typedKind
  const typedCtors = {}
  const typedConstructors = new WeakSet()
  const isTypedConstructor = WeakSet.prototype.has.bind(typedConstructors)
  for (const C of [Int8Array, Uint8Array, Uint8ClampedArray, Int16Array, Uint16Array, Int32Array,
    Uint32Array, Float16Array, Float32Array, Float64Array, BigInt64Array, BigUint64Array]) {
    typedCtors[C.name] = C
    typedConstructors.add(C)
  }
  const prim = (v) => primitive(v, 'number')
  const getterOf = (o, k) => Object.getOwnPropertyDescriptor(o, k).get
  const taLength = getterOf(TAP, 'length')
  const bufferLength = getterOf(ArrayBuffer.prototype, 'byteLength')
  const bufferDetached = getterOf(ArrayBuffer.prototype, 'detached')
  const viewBuffer = getterOf(DataView.prototype, 'buffer')
  const viewLength = getterOf(DataView.prototype, 'byteLength')
  const bufferIndex = (v) => {
    const i = toInteger(+prim(v))
    if (i < 0 || i > 9007199254740991) throw new RangeError('invalid array index')
    return i
  }
  const bufferArguments = (length, options) => {
    const n = bufferIndex(length)
    const limit = isObj(options) ? options.maxByteLength : undefined
    if (limit === undefined) return [n]
    const maxByteLength = bufferIndex(limit)
    if (n > maxByteLength) throw new RangeError('invalid array buffer max length')
    return [n, { maxByteLength }]
  }
  // ToLength and a relative index clamped to [0, len], as the natives read them.
  const toLength = (v) => {
    const n = toInteger(v)
    return n <= 0 ? 0 : Math.min(n, 9007199254740991)
  }
  const relativeIndex = (v, len, fallback) => {
    if (v === undefined) return fallback
    const n = toInteger(v)
    return n < 0 ? Math.max(len + n, 0) : Math.min(n, len)
  }
  // SpeciesConstructor (ECMA-262 7.3.22) checks for a constructor.
  const speciesOf = (o, fallback) => {
    const C = o.constructor
    if (C === undefined) return fallback
    if (!isObj(C)) throw new TypeError('not an object')
    const S = C[Symbol.species]
    if (S === undefined || S === null) return fallback
    if (!isConstructor(S)) throw new TypeError('not a constructor')
    return S
  }
  // TypedArrayCreateFromConstructor: the result must be a typed array, long enough for a length.
  const typedNew = (C, args) => {
    if (!isConstructor(C)) throw new TypeError('not a constructor')
    const r = args.length === 1 ? new C(args[0]) : new C(...args)
    const n = typedLength(r, args.length === 1)
    if (args.length === 1 && n < args[0]) throw new TypeError('TypedArray length is too small')
    return r
  }
  const typedSpecies = (o, args) => typedNew(speciesOf(o, typedCtors[typedKind(o)]), args)
  // Calls native `f` with each argument in `mask` converted to a primitive first.
  const primCall = (f, mask) => function (...a) {
    for (let i = 0; i < a.length; i++) if ((mask >> i) & 1) a[i] = prim(a[i])
    return nativeApply.call(f, this, a)
  }
  const typedFind = (o, f, self, from, step) => {
    const n = typedLength(o)
    callable(f)
    for (let i = from < 0 ? n - 1 : 0; i >= 0 && i < n; i += step) {
      const v = o[i]
      if (f.call(self, v, i, o)) return [i, v]
    }
    return [-1, undefined]
  }
  define(TAP, {
    every(f, self = undefined) {
      const n = typedLength(this)
      callable(f)
      for (let i = 0; i < n; i++) if (!f.call(self, this[i], i, this)) return false
      return true
    },
    some(f, self = undefined) {
      const n = typedLength(this)
      callable(f)
      for (let i = 0; i < n; i++) if (f.call(self, this[i], i, this)) return true
      return false
    },
    forEach(f, self = undefined) {
      const n = typedLength(this)
      callable(f)
      for (let i = 0; i < n; i++) f.call(self, this[i], i, this)
    },
    find(f, self = undefined) {
      return typedFind(this, f, self, 0, 1)[1]
    },
    findIndex(f, self = undefined) {
      return typedFind(this, f, self, 0, 1)[0]
    },
    findLast(f, self = undefined) {
      return typedFind(this, f, self, -1, -1)[1]
    },
    findLastIndex(f, self = undefined) {
      return typedFind(this, f, self, -1, -1)[0]
    },
    map(f, self = undefined) {
      const n = typedLength(this)
      callable(f)
      const out = typedSpecies(this, [n])
      for (let i = 0; i < n; i++) out[i] = f.call(self, this[i], i, this)
      return out
    },
    filter(f, self = undefined) {
      const n = typedLength(this)
      callable(f)
      const kept = []
      for (let i = 0; i < n; i++) {
        const v = this[i]
        if (f.call(self, v, i, this)) createData(kept, kept.length, v)
      }
      const out = typedSpecies(this, [kept.length])
      for (let i = 0; i < kept.length; i++) out[i] = kept[i]
      return out
    },
    reduce(f, ...init) {
      const n = typedLength(this)
      callable(f)
      let i = 0
      let acc
      if (init.length > 0) acc = init[0]
      else {
        if (n === 0) throw new TypeError('empty array')
        acc = this[0]
        i = 1
      }
      for (; i < n; i++) acc = f(acc, this[i], i, this)
      return acc
    },
    reduceRight(f, ...init) {
      const n = typedLength(this)
      callable(f)
      let i = n - 1
      let acc
      if (init.length > 0) acc = init[0]
      else {
        if (n === 0) throw new TypeError('empty array')
        acc = this[i]
        i--
      }
      for (; i >= 0; i--) acc = f(acc, this[i], i, this)
      return acc
    },
    toLocaleString() {
      const n = typedLength(this)
      let s = ''
      for (let i = 0; i < n; i++) {
        if (i > 0) s += ','
        const v = this[i]
        if (v !== undefined) {
          const result = typeof Intl === 'object'
            ? v.toLocaleString(arguments[0], arguments[1]) : v.toLocaleString()
          s += nativeString(primitive(result, 'string'))
        }
      }
      return s
    },
  })
  // IteratorToList reads next once and exhausts the iterator before element conversion.
  const iteratorToList = IteratorProto.toArray
  const typedSource = (src) => {
    const m = src[Symbol.iterator]
    if (m === undefined || m === null) return Object(src)
    if (typeof m !== 'function') throw new TypeError('value is not iterable')
    return nativeApply.call(iteratorToList, nativeApply.call(m, src, []), [])
  }
  define(TA, {
    from(src, f = undefined, self = undefined) {
      if (f !== undefined) callable(f)
      const list = typedSource(src)
      const n = toLength(+prim(list.length))
      const out = typedNew(this, [n])
      for (let i = 0; i < n; i++) out[i] = f === undefined ? list[i] : f.call(self, list[i], i)
      return out
    },
    of(...items) {
      const out = typedNew(this, [items.length])
      for (let i = 0; i < items.length; i++) out[i] = items[i]
      return out
    },
  })
  // Sorts with comparator `f`, which may detach or shrink the array: elements read first, sort
  // as numbers, and write back while the array still has room (ECMA-262 23.2.3.29).
  const typedSortWith = (o, out, f) => {
    const n = typedLength(o)
    const items = []
    for (let i = 0; i < n; i++) items.push(o[i])
    items.sort((a, b) => {
      const r = prim(f(a, b))
      return r !== r ? 0 : +r
    })
    for (let i = 0; i < n; i++) out[i] = items[i]
    return out
  }
  const taCopyWithin = TAP.copyWithin
  const taFill = TAP.fill
  const taJoin = TAP.join
  const taSet = TAP.set
  const taWith = TAP.with
  const arrayJoin = Array.prototype.join
  // Coercion can change the backing store. Keep the original range but read live elements.
  const typedSearch = (search) => function (value, from) {
    const n = typedLength(this)
    const x = toInteger(+prim(from))
    if (n === nativeApply.call(taLength, this, [])) {
      return nativeApply.call(search, this, [value, x])
    }
    const last = search === taLastIndexOf
    const includes = search === taIncludes
    let i = x < 0 ? n + x : x
    if (last) i = Math.min(i, n - 1)
    else i = Math.max(i, 0)
    for (; i >= 0 && i < n; i += last ? -1 : 1) {
      const item = this[i]
      if (includes) {
        if (item === value || (item !== item && value !== value)) return true
      } else if (item !== undefined && item === value) return i
    }
    return includes ? false : -1
  }
  const taLastIndexOf = TAP.lastIndexOf
  const taIncludes = TAP.includes
  const typedValue = (o, v) => {
    const kind = typedKind(o)
    const p = prim(v)
    if (kind !== 'BigInt64Array' && kind !== 'BigUint64Array') return +p
    if (typeof p === 'number') throw new TypeError('expected BigInt')
    return BigInt(p)
  }
  const slowTyped = {
    typedPut: function typedPut(o, k, v) {
      const p = prim(v)
      o[k] = p
      return v
    },
    typedAt(index) {
      const n = typedLength(this)
      const x = toInteger(+prim(index))
      const i = x < 0 ? n + x : x
      return i < 0 || i >= n ? undefined : this[i]
    },
    typedCopyWithin(target, start, end) {
      const n = typedLength(this)
      const to = relativeIndex(prim(target), n, 0)
      const from = relativeIndex(prim(start), n, 0)
      const stop = relativeIndex(prim(end), n, n)
      if (from >= stop || to === n) return this
      return nativeApply.call(taCopyWithin, this, [to, from, Math.min(stop, from + n - to)])
    },
    typedFill(value, start, end) {
      const n = typedLength(this)
      const v = typedValue(this, value)
      const s = relativeIndex(prim(start), n, 0)
      const e = relativeIndex(prim(end), n, n)
      return nativeApply.call(taFill, this, [v, s, e])
    },
    typedIndexOf: typedSearch(TAP.indexOf),
    typedLastIndexOf: typedSearch(taLastIndexOf),
    typedIncludes: typedSearch(taIncludes),
    typedJoin: function join(sep) {
      const n = typedLength(this)
      const s = sep === undefined ? ',' : nativeString(primitive(sep, 'string'))
      if (!n) return ''
      if (n === nativeApply.call(taLength, this, [])) return nativeApply.call(taJoin, this, [s])
      const items = new Array(n)
      for (let i = 0; i < n; i++) items[i] = this[i]
      return nativeApply.call(arrayJoin, items, [s])
    },
    typedWith(index, value) {
      const n = typedLength(this)
      const x = toInteger(+prim(index))
      const i = x < 0 ? n + x : x
      const v = typedValue(this, value)
      const m = nativeApply.call(taLength, this, [])
      if (i < 0 || i >= m) throw new RangeError('invalid index')
      if (n === m) return nativeApply.call(taWith, this, [i, v])
      const out = new typedCtors[typedKind(this)](n)
      for (let k = 0; k < n; k++) out[k] = k === i ? v : this[k]
      return out
    },
    typedSort: function sort(f) {
      return typedSortWith(this, this, f)
    },
    typedToSorted: function toSorted(f) {
      typedLength(this)
      return typedSortWith(this, new typedCtors[typedKind(this)](typedLength(this)), f)
    },
    typedSet: function set(src, offset) {
      const off = toInteger(+prim(offset))
      if (off < 0) throw new RangeError('invalid offset')
      if (typedKind(src) !== undefined) return nativeApply.call(taSet, this, [src, off])
      const len = typedLength(this)
      if (src === undefined || src === null) throw new TypeError('not an object')
      const o = Object(src)
      const n = toLength(+prim(o.length))
      if (n + off > len) throw new RangeError('invalid array length')
      for (let i = 0; i < n; i++) this[off + i] = o[i]
    },
    typedSlice: function slice(start, end) {
      const n = typedLength(this)
      const s = relativeIndex(prim(start), n, 0)
      const e = relativeIndex(prim(end), n, n)
      const count = Math.max(e - s, 0)
      const out = typedSpecies(this, [count])
      if (count === 0) return out
      const m = Math.min(count, typedLength(this) - s)
      if (m > 0 && typedKind(out) === typedKind(this)) {
        const size = typedCtors[typedKind(this)].BYTES_PER_ELEMENT
        const bytes = (a, offset) => new Uint8Array(taBuffer.call(a), taOffset.call(a) + offset, m * size)
        const source = bytes(this, s * size)
        const target = bytes(out, 0)
        for (let i = 0; i < m * size; i++) target[i] = source[i]
        return out
      }
      for (let i = 0; i < m; i++) out[i] = this[s + i]
      return out
    },
    typedSubarray: function subarray(start, end) {
      const n = nativeApply.call(taLength, this, [])
      const b = relativeIndex(prim(start), n, 0)
      const e = relativeIndex(prim(end), n, n)
      const kind = typedCtors[typedKind(this)]
      const args = I.subarrayArgs(this, Math.max(e - b, 0), end)
      args[1] += b * kind.BYTES_PER_ELEMENT
      return typedNew(speciesOf(this, kind), args)
    },
    toBase64: function toBase64(options) {
      const o = options === undefined ? undefined : { alphabet: options.alphabet, omitPadding: options.omitPadding }
      return nativeApply.call(Uint8Array.prototype.toBase64, this, [o])
    },
    fromBase64: function fromBase64(s, options) {
      const o = options === undefined ? undefined : { alphabet: options.alphabet, lastChunkHandling: options.lastChunkHandling }
      return nativeFromBase64(s, o)
    },
    setFromBase64: function setFromBase64(s, options) {
      const o = options === undefined ? undefined : { alphabet: options.alphabet, lastChunkHandling: options.lastChunkHandling }
      return nativeApply.call(Uint8Array.prototype.setFromBase64, this, [s, o])
    },
    ArrayBuffer(len, options) {
      return new NativeArrayBuffer(...bufferArguments(len, options))
    },
    DataView(buffer, ...rest) {
      return new NativeDataView(buffer, ...rest.map(prim))
    },
    bufferResize: primCall(ArrayBuffer.prototype.resize, 1),
    bufferTransfer: primCall(ArrayBuffer.prototype.transfer, 1),
    bufferTransferFixed: primCall(ArrayBuffer.prototype.transferToFixedLength, 1),
    bufferTransferImmutable: primCall(ArrayBuffer.prototype.transferToImmutable, 1),
    bufferSliceImmutable(start, end) {
      const n = nativeApply.call(bufferLength, this, [])
      const s = relativeIndex(+prim(start), n, 0)
      const e = end === undefined ? n : relativeIndex(+prim(end), n, n)
      if (nativeApply.call(bufferDetached, this, [])) throw new TypeError('ArrayBuffer is detached')
      if (e > nativeApply.call(bufferLength, this, [])) throw new RangeError('invalid end')
      return nativeApply.call(nativeSliceImmutable, this, [s, e])
    },
    bufferSlice: function slice(start, end) {
      const n = nativeApply.call(bufferLength, this, [])
      const s = relativeIndex(prim(start), n, 0)
      const e = relativeIndex(prim(end), n, n)
      const count = Math.max(e - s, 0)
      const C = speciesOf(this, NativeArrayBuffer)
      const out = new C(count)
      if (out === this) throw new TypeError('cannot use identical ArrayBuffer')
      if (nativeApply.call(bufferLength, out, []) < count) throw new TypeError('new ArrayBuffer is too small')
      const len = nativeApply.call(bufferLength, this, [])
      const m = Math.min(count, Math.max(len - s, 0))
      const source = new Uint8Array(this, Math.min(s, len), m)
      nativeApply.call(taSet, new Uint8Array(out), [source])
      return out
    },
    arrayToString: function toString() {
      const o = toObj(this)
      const join = o.join
      return nativeApply.call(typeof join === 'function' ? join : objectString, o, [])
    },
  }
  const NativeArrayBuffer = ArrayBuffer
  const NativeDataView = DataView
  const nativeSliceImmutable = ArrayBuffer.prototype.sliceToImmutable
  const nativeFromBase64 = Uint8Array.fromBase64
  // A cell owns one agent. Views share the same backing store across growth and snapshots.
  const setProto = Object.setPrototypeOf
  class SharedArrayBuffer {
    constructor(length, options = undefined) {
      const args = bufferArguments(length, options)
      const proto = new.target.prototype
      const b = I.shareBuffer(new ArrayBuffer(...args))
      return setProto(b, isObj(proto) ? proto : SharedArrayBuffer.prototype)
    }
    static get [Symbol.species]() { return this }
    get byteLength() { return I.sharedInfo(this) }
    get maxByteLength() { return I.sharedInfo(this, false) }
    get growable() { return I.sharedInfo(this, true) }
    grow(length) {
      if (!I.sharedInfo(this, true)) throw new TypeError('fixed shared buffer')
      I.growBuffer(this, bufferIndex(length))
    }
    slice(start, end) {
      const n = I.sharedInfo(this)
      const s = relativeIndex(+prim(start), n, 0)
      const e = end === undefined ? n : relativeIndex(+prim(end), n, n)
      const count = Math.max(e - s, 0)
      const C = speciesOf(this, SharedArrayBuffer)
      const out = new C(count)
      if (out === this || I.sharedInfo(out) < count) throw new TypeError('invalid shared buffer')
      nativeApply.call(taSet, new Uint8Array(out), [new Uint8Array(this, s, count)])
      return out
    }
  }
  defineProp(SharedArrayBuffer.prototype, Symbol.toStringTag, {
    value: 'SharedArrayBuffer', configurable: true,
  })
  define(g, { SharedArrayBuffer })

  // ECMA-262 25.4. Convert every argument before the uninterrupted read and write.
  const atomicAccess = (a, index, op) => {
    const waitable = op === 'wait' || op === 'notify'
    const n = typedLength(a, !waitable && op !== 'load')
    const k = typedKind(a)
    if (waitable ? k !== 'Int32Array' && k !== 'BigInt64Array' :
      k === 'Uint8ClampedArray' || k === 'Float16Array' || k === 'Float32Array' || k === 'Float64Array') {
      throw new TypeError('invalid atomic view')
    }
    if (op === 'wait' && !I.isShared(nativeApply.call(taBuffer, a, []))) {
      throw new TypeError('shared buffer required')
    }
    const i = bufferIndex(index)
    if (i >= n) throw new RangeError('invalid atomic index')
    return i
  }
  const atomicOperand = (k, value) => {
    const v = prim(value)
    if (k !== 'BigInt64Array' && k !== 'BigUint64Array') return toInteger(+v) + 0
    if (typeof v === 'number') throw new TypeError('BigInt required')
    return nativeBigInt(v)
  }
  const atomicBits = (k, v) => {
    switch (k) {
      case 'Int8Array': return v << 24 >> 24
      case 'Uint8Array': return v & 255
      case 'Int16Array': return v << 16 >> 16
      case 'Uint16Array': return v & 65535
      case 'Int32Array': return v | 0
      case 'Uint32Array': return v >>> 0
      case 'BigInt64Array': return nativeAsIntN(64, v)
      case 'BigUint64Array': return nativeAsUintN(64, v)
    }
  }
  const atomicOp = (a, index, op, value, replacement) => {
    const i = atomicAccess(a, index, op)
    const k = typedKind(a)
    const v = op === 'load' ? undefined : atomicOperand(k, value)
    const r = op === 'compare' ? atomicOperand(k, replacement) : undefined
    typedLength(a, op !== 'load')
    const old = a[i]
    switch (op) {
      case 'add': a[i] = old + v; break
      case 'and': a[i] = old & v; break
      case 'or': a[i] = old | v; break
      case 'xor': a[i] = old ^ v; break
      case 'sub': a[i] = old - v; break
      case 'exchange': a[i] = v; break
      case 'store': a[i] = v; return v
      case 'compare': if (old === atomicBits(k, v)) a[i] = r
    }
    return old
  }
  const taBuffer = getterOf(TAP, 'buffer')
  const taOffset = getterOf(TAP, 'byteOffset')
  WeakMap.prototype.set.call(cluster.shared, Object.prototype, SharedArrayBuffer.prototype)
  const sharedPrototype = WeakMap.prototype.get.bind(cluster.shared)
  const waiters = cluster.waiters
  const getWaiters = waiters.get.bind(waiters)
  const setWaiters = waiters.set.bind(waiters)
  const waitQueue = (a, i, create) => {
    const b = nativeApply.call(taBuffer, a, [])
    const offset = nativeApply.call(taOffset, a, []) + i * typedCtors[typedKind(a)].BYTES_PER_ELEMENT
    let queues = getWaiters(b)
    if (!create) return queues && queues[offset]
    if (!queues) setWaiters(b, queues = Object.create(null))
    if (!queues[offset]) {
      queues[offset] = { head: null, tail: null, clear() { delete queues[offset] } }
    }
    return queues[offset]
  }
  const settleWait = (queue, w, result) => {
    if (!w.resolve) return
    if (w.prev) w.prev.next = w.next
    else queue.head = w.next
    if (w.next) w.next.prev = w.prev
    else queue.tail = w.prev
    if (!queue.head) queue.clear()
    w.resolve(result)
    w.resolve = w.prev = w.next = null
  }
  // Hosts with a scheduler can park this stack until a notify or the deadline.
  const atomicWait = (a, index, value, timeout, asyncMode) => {
    const i = atomicAccess(a, index, 'wait')
    const k = typedKind(a)
    const expected = atomicBits(k, atomicOperand(k, value))
    const t = +prim(timeout)
    if (!asyncMode && cluster.canBlock === false) throw new TypeError('agent cannot block')
    const result = a[i] !== expected ? 'not-equal' : 'timed-out'
    if (result === 'not-equal' || t <= 0) return asyncMode ? { async: false, value: result } : result
    if (!asyncMode && !cluster.park) {
      if (t !== t || t === Infinity) throw new TypeError('agent cannot block')
      return result
    }
    const queue = waitQueue(a, i, true)
    const enqueue = resolve => {
      const w = { resolve, prev: queue.tail, next: null }
      if (queue.tail) queue.tail.next = w
      else queue.head = w
      queue.tail = w
      if (t < Infinity && typeof g.setTimeout === 'function') g.setTimeout(() => {
        settleWait(queue, w, 'timed-out')
      }, t)
    }
    if (!asyncMode) return cluster.park(enqueue)
    return { async: true, value: new Promise(enqueue) }
  }
  const Atomics = {}
  defineProp(Atomics, Symbol.toStringTag, { value: 'Atomics', configurable: true })
  define(Atomics, {
    add(a, i, v) { return atomicOp(a, i, 'add', v) },
    and(a, i, v) { return atomicOp(a, i, 'and', v) },
    compareExchange(a, i, v, r) {
      if (cluster.poll) cluster.poll()
      return atomicOp(a, i, 'compare', v, r)
    },
    exchange(a, i, v) { return atomicOp(a, i, 'exchange', v) },
    isLockFree(size) {
      const n = toInteger(+prim(size))
      return n === 1 || n === 2 || n === 4 || n === 8
    },
    load(a, i) {
      if (cluster.poll) cluster.poll()
      return atomicOp(a, i, 'load')
    },
    notify(a, index, count) {
      const i = atomicAccess(a, index, 'notify')
      const limit = count === undefined ? Infinity : toInteger(+prim(count))
      if (!I.isShared(nativeApply.call(taBuffer, a, []))) return 0
      const queue = waitQueue(a, i, false)
      let n = 0
      while (n < limit && queue && queue.head) {
        settleWait(queue, queue.head, 'ok')
        n++
      }
      return n
    },
    or(a, i, v) { return atomicOp(a, i, 'or', v) },
    pause(n = undefined) {
      if (n !== undefined && !Number.isInteger(n)) throw new TypeError('integer required')
    },
    store(a, i, v) { return atomicOp(a, i, 'store', v) },
    sub(a, i, v) { return atomicOp(a, i, 'sub', v) },
    wait(a, i, v, t) { return atomicWait(a, i, v, t, false) },
    waitAsync(a, i, v, t) { return atomicWait(a, i, v, t, true) },
    xor(a, i, v) { return atomicOp(a, i, 'xor', v) },
  })
  define(g, { Atomics })
  for (const C of Object.values(typedCtors)) {
    slowTyped['typed' + C.name] = function (src, ...rest) {
      if (I.isBuffer(src)) {
        const offset = bufferIndex(rest[0])
        if (offset % C.BYTES_PER_ELEMENT) throw new RangeError('invalid offset')
        return new C(src, offset, rest[1] === undefined ? undefined : bufferIndex(rest[1]))
      }
      const list = typedSource(src)
      const n = toLength(+prim(list.length))
      const out = new C(n)
      for (let i = 0; i < n; i++) out[i] = list[i]
      return out
    }
  }
  for (const name of ['Int8', 'Uint8', 'Int16', 'Uint16', 'Int32', 'Uint32', 'Float16', 'Float32',
    'Float64', 'BigInt64', 'BigUint64']) {
    slowTyped['dvGet' + name] = primCall(DataView.prototype['get' + name], 1)
    const setter = DataView.prototype['set' + name]
    slowTyped['dvSet' + name] = function (offset, value, little) {
      return nativeApply.call(setter, this, [bufferIndex(offset), prim(value), little])
    }
  }
  I.register(slowTyped)
  // The RegExp protocol (ECMA-262 22.2.6 and 22.1.3). A String method asks a pattern for its
  // Symbol method, and each RegExp Symbol method runs `exec` through RegExpExec. A pristine
  // RegExp, whose own state and builtins are as the realm made them, takes the natives, which
  // no user code can observe.
  // The realm's constructor, which a replaced `globalThis.RegExp` does not change.
  const RegExpCtor = RegExp
  const RP = RegExp.prototype
  const statics = I.regexpStatics()
  const sliceMatch = Function.prototype.call.bind(SP.slice)
  const legacy = (name, index) => {
    const desc = {
      configurable: true,
      get() {
        if (this !== RegExpCtor || statics[0] === null) throw new TypeError('invalid RegExp receiver')
        if (statics[0] === undefined) return ''
        if (index === -1) return statics[0]
        if (index === -2) return sliceMatch(statics[1], 0, statics[2])
        if (index === -3) return sliceMatch(statics[1], statics[3])
        const offset = 2 + 2 * index
        if (statics[offset] < 0) return ''
        return sliceMatch(statics[1], statics[offset], statics[offset + 1])
      },
    }
    if (index === -1) desc.set = function (value) {
      if (this !== RegExpCtor) throw new TypeError('invalid RegExp receiver')
      statics[0] = `${value}`
    }
    defineProp(RegExpCtor, name, desc)
  }
  for (const [name, alias, index] of [
    ['input', '$_', -1], ['lastMatch', '$&', 0], ['lastParen', '$+', 10],
    ['leftContext', '$`', -2], ['rightContext', "$'", -3],
  ]) {
    legacy(name, index)
    legacy(alias, index)
  }
  for (let i = 1; i <= 9; i++) legacy('$' + i, i)
  const nativeExec = RP.exec
  const strMatch = SP.match
  const strSearch = SP.search
  const strSplit = SP.split
  const flagsOf = Object.getOwnPropertyDescriptor(RP, 'flags').get
  // ToString (ECMA-262 7.1.17), which throws on a Symbol where String() does not.
  const toStr = (v) => `${v}`
  const coercible = (v) => {
    if (v === undefined || v === null) throw new TypeError('cannot convert to object')
  }
  const getMethod = (v, key) => {
    const f = v[key]
    if (f === undefined || f === null) return undefined
    callable(f)
    return f
  }
  const thisObject = (v) => {
    if (!isObj(v)) throw new TypeError('not an object')
    return v
  }
  // IsRegExp (ECMA-262 7.2.6).
  const isRegExp = (v) => {
    if (!isObj(v)) return false
    const m = v[Symbol.match]
    if (m !== undefined) return !!m
    return I.regexpKind(v) !== 0
  }
  for (const key of ['includes', 'startsWith', 'endsWith']) {
    const search = SP[key]
    I.register({
      [key](value, position) {
        coercible(this)
        const s = toStr(this)
        if (isRegExp(value)) throw new TypeError('argument must not be a RegExp')
        return search.call(s, toStr(value), position)
      },
    })
  }
  const stringIteratorProto = Object.create(IteratorProto)
  define(stringIteratorProto, { next: Object.getPrototypeOf([][Symbol.iterator]()).next })
  Object.defineProperty(stringIteratorProto, Symbol.toStringTag, {
    value: 'String Iterator', configurable: true,
  })
  I.register({ stringIteratorProto })
  // The RegExp constructor with an object pattern (ECMA-262 22.2.4.1), which the native
  // sends here. A call returns a RegExp pattern whose `constructor` is RegExp itself.
  const regexpWith = (pattern, flags, called, newTarget) => {
    const patternIsRegExp = isRegExp(pattern)
    if (called && patternIsRegExp && flags === undefined && pattern.constructor === RegExpCtor) {
      return pattern
    }
    let P = pattern
    let F = flags
    if (I.regexpKind(pattern) !== 0) {
      const original = I.regexpOriginal(pattern)
      P = original[0]
      if (flags === undefined) F = original[1]
    } else if (patternIsRegExp) {
      P = pattern.source
      if (flags === undefined) F = pattern.flags
    }
    // RegExpAlloc reads the prototype after the internal slots but before ToString.
    let proto
    if (newTarget) {
      proto = newTarget.prototype
      if (!isObj(proto)) proto = I.realmPrototype(newTarget, RegExpCtor, RegExpCtor.prototype)
    }
    const result = new RegExpCtor(P === undefined ? '' : toStr(P), F === undefined ? '' : toStr(F))
    return newTarget ? setProto(result, proto) : result
  }
  I.register({
    RegExpCall(pattern, flags) {
      return regexpWith(pattern, flags, true)
    },
    RegExpNew(pattern, flags) {
      return regexpWith(pattern, flags, false)
    },
  })
  const requireGlobal = (v, name) => {
    if (!isRegExp(v)) return
    const flags = v.flags
    coercible(flags)
    if (!toStr(flags).includes('g')) throw new TypeError(`${name} must be called with a global RegExp`)
  }
  // RegExpExec (ECMA-262 22.2.7.1).
  const regexpExec = (r, s) => {
    const exec = r.exec
    if (typeof exec === 'function') {
      const result = exec.call(r, s)
      if (!isObj(result) && result !== null) {
        throw new TypeError('RegExp exec method must return an object or null')
      }
      return result
    }
    if (I.regexpKind(r) === 0) throw new TypeError('RegExp object expected')
    return nativeExec.call(r, s)
  }
  const advanceIndex = (s, i, unicode) => {
    if (!unicode || i + 1 >= s.length) return i + 1
    const cp = s.codePointAt(i)
    return cp > 0xffff ? i + 2 : i + 1
  }
  const advanceEmpty = (rx, s, unicode) => {
    rx.lastIndex = advanceIndex(s, toLength(rx.lastIndex), unicode)
  }
  const isUnicode = (flags) => flags.includes('u') || flags.includes('v')
  const regexpFrom = (pattern, flags) => new RegExpCtor(pattern === undefined ? '' : toStr(pattern), flags)
  const ctorGuard = () => ctorGuardValue
  const pristine = (r) => I.regexpKind(r) === 2 && I.guardHolds(RP, rpGuard) &&
    I.guardHolds(RegExpCtor, ctorGuard())
  const nativeTest = RP.test
  const flagNames = [['hasIndices', 'd'], ['global', 'g'], ['ignoreCase', 'i'], ['multiline', 'm'],
    ['dotAll', 's'], ['unicode', 'u'], ['unicodeSets', 'v'], ['sticky', 'y']]
  const regexpAccessors = {
    // get RegExp.prototype.flags (ECMA-262 22.2.6.4), which reads each flag's getter.
    get flags() {
      const r = thisObject(this)
      let out = ''
      for (const entry of flagNames) if (r[entry[0]]) out += entry[1]
      return out
    },
  }
  define(RP, {
    // RegExp.prototype.test (ECMA-262 22.2.6.16), through RegExpExec.
    test(string) {
      const r = thisObject(this)
      const s = toStr(string)
      if (pristine(r)) return nativeTest.call(r, s)
      return regexpExec(r, s) !== null
    },
    toString() {
      const r = thisObject(this)
      return '/' + toStr(r.source) + '/' + toStr(r.flags)
    },
  })
  Object.defineProperty(RP, 'flags', {
    get: Object.getOwnPropertyDescriptor(regexpAccessors, 'flags').get,
    configurable: true,
  })
  const regexpMethods = {
    [Symbol.match](string) {
      const rx = thisObject(this)
      const s = toStr(string)
      if (pristine(rx)) return strMatch.call(s, rx)
      const flags = toStr(rx.flags)
      if (!flags.includes('g')) return regexpExec(rx, s)
      const unicode = isUnicode(flags)
      rx.lastIndex = 0
      const a = []
      for (;;) {
        const result = regexpExec(rx, s)
        if (result === null) return a.length === 0 ? null : a
        const m = toStr(result[0])
        a.push(m)
        if (m === '') advanceEmpty(rx, s, unicode)
      }
    },
    [Symbol.matchAll](string) {
      const r = thisObject(this)
      const s = toStr(string)
      const C = pristine(r) ? RegExpCtor : speciesOf(r, RegExpCtor)
      const flags = toStr(pristine(r) ? flagsOf.call(r) : r.flags)
      const matcher = new C(r, flags)
      matcher.lastIndex = toLength(r.lastIndex)
      return regexpStringIterator(matcher, s, flags.includes('g'), isUnicode(flags))
    },
    [Symbol.replace](string, replaceValue) {
      const rx = thisObject(this)
      const s = toStr(string)
      const functional = typeof replaceValue === 'function'
      const replaceStr = functional ? '' : toStr(replaceValue)
      if (pristine(rx)) {
        if (functional) return replaceWith(s, rx, replaceValue, false)
        return I.replace(s, rx, replaceStr, false)
      }
      const flags = toStr(rx.flags)
      const global = flags.includes('g')
      const unicode = global && isUnicode(flags)
      if (global) rx.lastIndex = 0
      const results = []
      for (;;) {
        const result = regexpExec(rx, s)
        if (result === null) break
        createData(results, results.length, result)
        if (!global) break
        if (toStr(result[0]) === '') advanceEmpty(rx, s, unicode)
      }
      return replaceResults(s, results, functional, replaceValue, replaceStr)
    },
    [Symbol.search](string) {
      const rx = thisObject(this)
      const s = toStr(string)
      if (pristine(rx)) return strSearch.call(s, rx)
      const previous = rx.lastIndex
      if (!Object.is(previous, 0)) rx.lastIndex = 0
      const result = regexpExec(rx, s)
      if (!Object.is(rx.lastIndex, previous)) rx.lastIndex = previous
      return result === null ? -1 : result.index
    },
    [Symbol.split](string, limit) {
      const rx = thisObject(this)
      const s = toStr(string)
      // The native split searches from each position, which a sticky separator does not, so
      // a sticky one splits through the protocol.
      const plain = limit === undefined || typeof limit === 'number'
      if (plain && s.length > 0 && pristine(rx) && !rx.sticky) return strSplit.call(s, rx, limit)
      return splitSlow(rx, s, limit)
    },
  }
  // The rest of RegExp.prototype[@@replace] after its matches (ECMA-262 22.2.6.11, 14 on).
  const replaceResults = (s, results, functional, replaceValue, replaceStr) => {
    let out = ''
    let next = 0
    for (const result of results) {
      const n = Math.max(toLength(result.length) - 1, 0)
      const matched = toStr(result[0])
      const position = Math.max(Math.min(toInteger(result.index), s.length), 0)
      const captures = []
      for (let i = 1; i <= n; i++) {
        const c = result[i]
        createData(captures, captures.length, c === undefined ? undefined : toStr(c))
      }
      let groups = result.groups
      let replacement
      if (functional) {
        const args = [matched, ...captures, position, s]
        if (groups !== undefined) createData(args, args.length, groups)
        replacement = toStr(nativeApply.call(replaceValue, undefined, args))
      } else {
        // ToObject (ECMA-262 7.1.18), which throws on null where Object() does not.
        if (groups === null) throw new TypeError('cannot convert to object')
        if (groups !== undefined) groups = Object(groups)
        replacement = substitution(matched, s, position, captures, groups, replaceStr)
      }
      if (position >= next) {
        out += s.slice(next, position) + replacement
        next = position + matched.length
      }
    }
    return next >= s.length ? out : out + s.slice(next)
  }
  // GetSubstitution (ECMA-262 22.1.3.19.1).
  const substitution = (matched, str, position, captures, groups, template) => {
    const m = captures.length
    let out = ''
    let i = 0
    while (i < template.length) {
      const c = template[i]
      const d = template[i + 1]
      if (c !== '$' || d === undefined) {
        out += c
        i++
      } else if (d === '$') {
        out += '$'
        i += 2
      } else if (d === '&') {
        out += matched
        i += 2
      } else if (d === '`') {
        out += str.slice(0, position)
        i += 2
      } else if (d === "'") {
        out += str.slice(Math.min(position + matched.length, str.length))
        i += 2
      } else if (d >= '0' && d <= '9') {
        let index = d.charCodeAt(0) - 48
        let digits = 1
        const e = template[i + 2]
        if (e !== undefined && e >= '0' && e <= '9') {
          const two = index * 10 + e.charCodeAt(0) - 48
          if (two >= 1 && two <= m) {
            index = two
            digits = 2
          }
        }
        if (index >= 1 && index <= m) {
          const capture = captures[index - 1]
          if (capture !== undefined) out += capture
          i += 1 + digits
        } else {
          out += '$'
          i++
        }
      } else if (d === '<' && groups !== undefined) {
        const gt = template.indexOf('>', i)
        if (gt < 0) {
          out += '$<'
          i += 2
        } else {
          const capture = groups[template.slice(i + 2, gt)]
          if (capture !== undefined) out += toStr(capture)
          i = gt + 1
        }
      } else {
        out += '$'
        i++
      }
    }
    return out
  }
  // RegExp.prototype[@@split] (ECMA-262 22.2.6.14), through a sticky copy from the species.
  const splitSlow = (rx, s, limit) => {
    const C = speciesOf(rx, RegExpCtor)
    const flags = toStr(rx.flags)
    const unicode = isUnicode(flags)
    const splitter = new C(rx, flags.includes('y') ? flags : flags + 'y')
    const a = []
    const lim = limit === undefined ? 2 ** 32 - 1 : Number(limit) >>> 0
    if (lim === 0) return a
    if (s.length === 0) {
      if (regexpExec(splitter, s) === null) createData(a, 0, s)
      return a
    }
    let p = 0
    let q = 0
    while (q < s.length) {
      splitter.lastIndex = q
      const z = regexpExec(splitter, s)
      const e = z === null ? p : Math.min(toLength(splitter.lastIndex), s.length)
      if (z === null || e === p) {
        q = advanceIndex(s, q, unicode)
        continue
      }
      createData(a, a.length, s.slice(p, q))
      if (a.length === lim) return a
      p = e
      const n = toLength(z.length)
      for (let i = 1; i < n; i++) {
        createData(a, a.length, z[i])
        if (a.length === lim) return a
      }
      q = p
    }
    createData(a, a.length, s.slice(p))
    return a
  }
  // %RegExpStringIteratorPrototype% (ECMA-262 22.2.9). The private fields are the iterator's
  // internal slots, so `next` on any other object throws.
  class RegExpStringIterator {
    #r
    #s
    #global
    #unicode
    #done = false
    constructor(r, s, global, unicode) {
      this.#r = r
      this.#s = s
      this.#global = global
      this.#unicode = unicode
    }
    static step(it) {
      if (!isObj(it) || !(#r in it)) throw new TypeError('not a RegExp String Iterator')
      if (it.#done) return { value: undefined, done: true }
      const match = regexpExec(it.#r, it.#s)
      if (match === null) {
        it.#done = true
        return { value: undefined, done: true }
      }
      if (!it.#global) it.#done = true
      else if (toStr(match[0]) === '') advanceEmpty(it.#r, it.#s, it.#unicode)
      return { value: match, done: false }
    }
  }
  const getMatchStep = WeakMap.prototype.get.bind(cluster.matches)
  const setMatchStep = WeakMap.prototype.set.bind(cluster.matches)
  const regexpIteratorProto = Object.create(IteratorProto)
  define(regexpIteratorProto, {
    next() {
      const step = getMatchStep(this)
      if (!step) throw new TypeError('not a RegExp String Iterator')
      return step(this)
    },
  })
  Object.defineProperty(regexpIteratorProto, Symbol.toStringTag, {
    value: 'RegExp String Iterator',
    configurable: true,
  })
  const regexpStringIterator = (r, s, global, unicode) => {
    const it = new RegExpStringIterator(r, s, global, unicode)
    setMatchStep(it, RegExpStringIterator.step)
    return Object.setPrototypeOf(it, regexpIteratorProto)
  }
  for (const key of Object.getOwnPropertySymbols(regexpMethods)) {
    Object.defineProperty(RP, key, { value: regexpMethods[key], writable: true, configurable: true })
  }
  // The String methods that delegate to a pattern (ECMA-262 22.1.3).
  define(SP, {
    match(regexp) {
      coercible(this)
      if (typeof this === 'string' && pristine(regexp)) return strMatch.call(this, regexp)
      if (isObj(regexp)) {
        const f = getMethod(regexp, Symbol.match)
        if (f !== undefined) return f.call(regexp, this)
      }
      const s = toStr(this)
      return regexpFrom(regexp, '')[Symbol.match](s)
    },
    matchAll(regexp) {
      coercible(this)
      if (typeof this === 'string' && pristine(regexp) && regexp.global) {
        return regexp[Symbol.matchAll](this)
      }
      if (isObj(regexp)) {
        requireGlobal(regexp, 'matchAll')
        const f = getMethod(regexp, Symbol.matchAll)
        if (f !== undefined) return f.call(regexp, this)
      }
      const s = toStr(this)
      return regexpFrom(regexp, 'g')[Symbol.matchAll](s)
    },
    replace(searchValue, replaceValue) {
      coercible(this)
      if (isObj(searchValue)) {
        const f = getMethod(searchValue, Symbol.replace)
        if (f !== undefined) return f.call(searchValue, this, replaceValue)
      }
      const s = toStr(this)
      const search = toStr(searchValue)
      if (typeof replaceValue === 'function') return replaceWith(s, search, replaceValue, false)
      return I.replace(s, search, toStr(replaceValue), false)
    },
    replaceAll(searchValue, replaceValue) {
      coercible(this)
      if (isObj(searchValue)) {
        requireGlobal(searchValue, 'replaceAll')
        const f = getMethod(searchValue, Symbol.replace)
        if (f !== undefined) return f.call(searchValue, this, replaceValue)
      }
      const s = toStr(this)
      const search = toStr(searchValue)
      if (typeof replaceValue === 'function') return replaceWith(s, search, replaceValue, true)
      return I.replace(s, search, toStr(replaceValue), true)
    },
    search(regexp) {
      coercible(this)
      if (isObj(regexp)) {
        const f = getMethod(regexp, Symbol.search)
        if (f !== undefined) return f.call(regexp, this)
      }
      const s = toStr(this)
      return regexpFrom(regexp, '')[Symbol.search](s)
    },
    split(separator, limit) {
      coercible(this)
      if (isObj(separator)) {
        const f = getMethod(separator, Symbol.split)
        if (f !== undefined) return f.call(separator, this, limit)
      }
      const s = toStr(this)
      const lim = limit === undefined ? limit : Number(limit) >>> 0
      return strSplit.call(s, separator === undefined ? separator : toStr(separator), lim)
    },
  })
  Object.defineProperty(RegExpCtor, Symbol.species, {
    get: Object.getOwnPropertyDescriptor({ get [Symbol.species]() { return this } }, Symbol.species).get,
    configurable: true,
  })
  const rpGuard = I.propGuard(RP)
  const ctorGuardValue = I.propGuard(RegExpCtor)
  // The generic Array methods (ECMA-262 23.1.3) for anything but a dense array of the realm:
  // holes, attributed elements, a fixed length, a subclass, or an array-like. The natives run
  // in their place on dense arrays (src/natives.zig, `thisArray` and `denseThis`).
  const maxLength = 2 ** 53 - 1
  const toObj = (v) => {
    if (v === undefined || v === null) throw new TypeError('cannot convert to object')
    if (typeof v === 'object') return v
    return Object(v)
  }
  const lengthOf = (o) => {
    const n = o.length
    if (typeof n === 'number' && n === (n >>> 0)) return n === 0 ? 0 : n
    return toLength(n)
  }
  // CreateDataPropertyOrThrow: the native defines it, and a proxy's trap runs here.
  const createData = (o, k, v) => {
    if (I.createData(o, k, v)) return
    Object.defineProperty(o, k, { value: v, writable: true, enumerable: true, configurable: true })
  }
  const growTo = (n) => {
    if (n > maxLength) throw new TypeError('invalid array length')
  }
  const deleteCount = (argc, skip, available) => {
    if (argc === 0) return 0
    if (argc === 1) return available
    return Math.min(Math.max(toInteger(skip), 0), available)
  }
  // ArraySpeciesCreate (ECMA-262 10.4.2.3).
  const speciesArray = (o, n) => {
    if (!arrayIs(o)) return new Array(n)
    let C = o.constructor
    if (isObj(C)) {
      if (I.foreignArray(C)) return new Array(n)
      C = C[Symbol.species]
      if (C === null) C = undefined
    }
    if (C === undefined) return new Array(n)
    if (!isConstructor(C)) throw new TypeError('not a constructor')
    return new C(n === 0 ? 0 : n)
  }
  // IsConcatSpreadable (ECMA-262 23.1.3.2.1).
  const spreadable = (e) => {
    if (!isObj(e)) return false
    const s = e[Symbol.isConcatSpreadable]
    return s !== undefined ? !!s : arrayIs(e)
  }
  // Moves element `from` to `to`, or deletes `to` when `from` is a hole.
  const moveElement = (o, from, to) => {
    if (from in o) o[to] = o[from]
    else delete o[to]
  }
  const searchStart = (from, len) => {
    const n = toInteger(from)
    return n >= 0 ? n : Math.max(len + n, 0)
  }
  // FlattenIntoArray (ECMA-262 23.1.3.13.1) with an explicit stack of sources.
  const flattenInto = (target, source, len, depth) => {
    const stack = [{ src: source, len, k: 0, depth }]
    let n = 0
    while (stack.length > 0) {
      const top = stack[stack.length - 1]
      if (top.k >= top.len) {
        stack.pop()
        continue
      }
      const k = top.k++
      if (!(k in top.src)) continue
      const e = top.src[k]
      if (top.depth > 0 && arrayIs(e)) {
        stack.push({ src: e, len: lengthOf(e), k: 0, depth: top.depth - 1 })
        continue
      }
      growTo(n + 1)
      createData(target, n++, e)
    }
    return n
  }
  I.register({
    arrayPush: function push(...items) {
      const o = toObj(this)
      const len = lengthOf(o)
      growTo(len + items.length)
      for (let i = 0; i < items.length; i++) o[len + i] = items[i]
      o.length = len + items.length
      return len + items.length
    },
    arrayPop: function pop() {
      const o = toObj(this)
      const len = lengthOf(o)
      if (len === 0) {
        o.length = 0
        return undefined
      }
      const v = o[len - 1]
      delete o[len - 1]
      o.length = len - 1
      return v
    },
    arrayShift: function shift() {
      const o = toObj(this)
      const len = lengthOf(o)
      if (len === 0) {
        o.length = 0
        return undefined
      }
      const first = o[0]
      for (let k = 1; k < len; k++) moveElement(o, k, k - 1)
      delete o[len - 1]
      o.length = len - 1
      return first
    },
    arrayUnshift: function unshift(...items) {
      const o = toObj(this)
      const len = lengthOf(o)
      const n = items.length
      if (n > 0) {
        growTo(len + n)
        for (let k = len; k > 0; k--) moveElement(o, k - 1, k + n - 1)
        for (let j = 0; j < n; j++) o[j] = items[j]
      }
      o.length = len + n
      return len + n
    },
    arraySlice: function slice(start, end) {
      const o = toObj(this)
      const len = lengthOf(o)
      let k = relativeIndex(start, len, 0)
      const end2 = relativeIndex(end, len, len)
      const a = speciesArray(o, Math.max(end2 - k, 0))
      let n = 0
      for (; k < end2; k++, n++) if (k in o) createData(a, n, o[k])
      a.length = n
      return a
    },
    arraySplice: function splice(...args) {
      const o = toObj(this)
      const len = lengthOf(o)
      const start = relativeIndex(args[0], len, 0)
      const del = deleteCount(args.length, args[1], len - start)
      const n = Math.max(args.length - 2, 0)
      growTo(len - del + n)
      const a = speciesArray(o, del)
      for (let k = 0; k < del; k++) if (start + k in o) createData(a, k, o[start + k])
      a.length = del
      if (n < del) {
        for (let k = start; k < len - del; k++) moveElement(o, k + del, k + n)
        for (let k = len; k > len - del + n; k--) delete o[k - 1]
      } else if (n > del) {
        for (let k = len - del; k > start; k--) moveElement(o, k + del - 1, k + n - 1)
      }
      for (let k = 0; k < n; k++) o[start + k] = args[k + 2]
      o.length = len - del + n
      return a
    },
    arrayConcat: function concat(...items) {
      const o = toObj(this)
      const a = speciesArray(o, 0)
      let n = 0
      for (let i = -1; i < items.length; i++) {
        const e = i < 0 ? o : items[i]
        if (!spreadable(e)) {
          growTo(n + 1)
          createData(a, n++, e)
          continue
        }
        const len = lengthOf(e)
        growTo(n + len)
        for (let k = 0; k < len; k++, n++) if (k in e) createData(a, n, e[k])
      }
      a.length = n
      return a
    },
    arrayReverse: function reverse() {
      const o = toObj(this)
      const len = lengthOf(o)
      for (let lower = 0; lower < Math.floor(len / 2); lower++) {
        const upper = len - lower - 1
        const hasLower = lower in o
        const lowerValue = hasLower ? o[lower] : undefined
        const hasUpper = upper in o
        const upperValue = hasUpper ? o[upper] : undefined
        if (hasUpper) o[lower] = upperValue
        else if (hasLower) delete o[lower]
        if (hasLower) o[upper] = lowerValue
        else if (hasUpper) delete o[upper]
      }
      return o
    },
    arrayIndexOf: function indexOf(x, from = undefined) {
      const o = toObj(this)
      const len = lengthOf(o)
      for (let k = len === 0 ? 0 : searchStart(from, len); k < len; k++) {
        if (k in o && o[k] === x) return k
      }
      return -1
    },
    arrayLastIndexOf: function lastIndexOf(x, ...rest) {
      const o = toObj(this)
      const len = lengthOf(o)
      if (len === 0) return -1
      const n = rest.length > 0 ? toInteger(rest[0]) : len - 1
      for (let k = n >= 0 ? Math.min(n, len - 1) : len + n; k >= 0; k--) {
        if (k in o && o[k] === x) return k
      }
      return -1
    },
    arrayIncludes: function includes(x, from = undefined) {
      const o = toObj(this)
      const len = lengthOf(o)
      for (let k = len === 0 ? 0 : searchStart(from, len); k < len; k++) {
        const v = o[k]
        if (v === x || (v !== v && x !== x)) return true
      }
      return false
    },
    arrayAt: function at(index) {
      const o = toObj(this)
      const len = lengthOf(o)
      const r = toInteger(index)
      const k = r >= 0 ? r : len + r
      return k < 0 || k >= len ? undefined : o[k]
    },
    arrayFill: function fill(value, start = undefined, end = undefined) {
      const o = toObj(this)
      const len = lengthOf(o)
      const first = relativeIndex(start, len, 0)
      const end2 = relativeIndex(end, len, len)
      for (let k = first; k < end2; k++) o[k] = value
      return o
    },
    arrayFlat: function flat(depth = undefined) {
      const o = toObj(this)
      const len = lengthOf(o)
      const d = depth === undefined ? 1 : Math.max(toInteger(depth), 0)
      const a = speciesArray(o, 0)
      flattenInto(a, o, len, d)
      return a
    },
  })
  // The native species getter, which `concat` recognizes without running JavaScript.
  Object.defineProperty(Array, Symbol.species, {
    get: Object.getOwnPropertyDescriptor(Object.getPrototypeOf(Int8Array), Symbol.species).get,
    configurable: true,
  })
  // ArraySetLength needs two independent conversions, even when the first changes v.
  const lengthValue = (v) => {
    const len = primitive(v, 'number') >>> 0
    if (len !== +primitive(v, 'number')) throw new RangeError('invalid array length')
    return len
  }
  const realmSlots = cluster.brands
  const readEntry = WeakMap.prototype.get
  const intlEntry = key => nativeApply.call(readEntry, cluster.intl, [key])
  // Remember intrinsic prototypes before guest code can replace the global constructors.
  const indexIntl = () => {
    if (!g.Intl) return
    const registry = cluster.intl || (cluster.intl = new WeakMap())
    const defaults = Object.create(null)
    for (const name of Object.getOwnPropertyNames(g.Intl)) {
      const ctor = g.Intl[name]
      if (typeof ctor !== 'function' || !ctor.prototype) continue
      defaults[name] = ctor.prototype
      WeakMap.prototype.set.call(registry, ctor, { name })
    }
    WeakMap.prototype.set.call(registry, Object.prototype, defaults)
  }
  const getRealm = WeakMap.prototype.get.bind(realmSlots)
  const setRealm = WeakMap.prototype.set.bind(realmSlots)
  const createRealm = () => I.realm(bootstrap, cluster)()
  const wrap = (value, reverse) => {
    if (!isObj(value)) return value
    if (typeof value !== 'function') throw new TypeError('object cannot cross realms')
    try {
      const wrapped = {
        invoke(...args) {
          try {
            const receiver = reverse(this, wrap)
            for (let i = 0; i < args.length; i++) args[i] = reverse(args[i], wrap)
            return wrap(applyIntrinsic(value, receiver, args), reverse)
          } catch {
            throw new TypeError('wrapped function failed')
          }
        },
      }.invoke
      const length = Object.hasOwn(value, 'length') ? value.length : 0
      const name = value.name
      defineProp(wrapped, 'length', { value: typeof length === 'number' && length > 0 ? Math.trunc(length) : 0 })
      defineProp(wrapped, 'name', { value: typeof name === 'string' ? name : '' })
      return wrapped
    } catch {
      throw new TypeError('cannot wrap function')
    }
  }
  class ShadowRealm {
    constructor() {
      setRealm(this, createRealm())
    }
    evaluate(sourceText) {
      const realm = getRealm(this)
      if (!realm) throw new TypeError('invalid realm')
      if (typeof sourceText !== 'string') throw new TypeError('expected source text')
      let script
      try {
        script = realm.compile(sourceText)
      } catch {
        throw new SyntaxError('invalid source text')
      }
      try {
        return wrap(script(), realm.wrap)
      } catch {
        throw new TypeError('realm evaluation failed')
      }
    }
    importValue(specifier, exportName) {
      const realm = getRealm(this)
      if (!realm) throw new TypeError('invalid realm')
      const name = toStr(specifier)
      if (typeof exportName !== 'string') throw new TypeError('expected export name')
      return new Promise((resolve, reject) => {
        const fail = () => reject(new TypeError('realm import failed'))
        if (!realm.load) return fail()
        realm.load(3, name, undefined, null).then(namespace => {
          try {
            if (!Object.hasOwn(namespace, exportName)) return fail()
            resolve(wrap(namespace[exportName], realm.wrap))
          } catch { fail() }
        }, fail)
      })
    }
  }
  defineProp(ShadowRealm.prototype, Symbol.toStringTag, { value: 'ShadowRealm', configurable: true })
  defineProp(g, 'ShadowRealm', { value: ShadowRealm, configurable: true, writable: true })
  I.register({ createRealm, indexIntl, installPark(park, poll, canBlock) {
    cluster.park = park
    cluster.poll = poll
    cluster.canBlock = canBlock
  } })
  // An instruction met an object whose conversion runs JavaScript: it converts here, and the
  // instruction runs again with the primitive (src/run.zig, `convert`).
  I.register({
    convertForRetry(v, hint, depth, pc) {
      if (hint === 2) return I.converted(depth, pc, v, lengthValue(v))
      I.converted(depth, pc, v, primitive(v, hint === 1 ? 'string' : 'number'))
    },
  })
  if (child) {
    if (I.initializers) {
      for (const init of I.initializers) init.call(g)
      indexIntl()
    }
    if (I.initializeModules) {
      I.imports.performThen = I.performThen
      I.initializeModules(I.imports)
      I.register({}, I.imports.modules)
    }
    I.orderRealm()
    return {
      global: g, evalScript: I.evalScript, createRealm, compile: I.compileRealm,
      wrap, load: I.imports?.modules,
    }
  }
})(globalThis, __intrinsics)
