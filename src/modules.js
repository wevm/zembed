// ES modules (ECMA-262 16.2.1): the registry, linking, evaluation, and namespace objects.
// The registry belongs to one realm and survives a snapshot with the rest of that realm.
// `js.loadModule` compiles each module (src/compiler.zig, `compileModule`) and registers
// it here, and only builds with modules run this script (`js.enableModules`).
//
// A module's environment is an array of boxes, indexed by the declarations of its top
// function. Linking makes the module's own boxes, binds each import to the box of the
// binding it resolves to in the exporting module, and makes the top-level functions. The
// body closure captures the array, so imports are live bindings with no indirection.
(function initializeModules(I) {
  'use strict'
  // The intrinsics the linker calls, read once before any module runs, so code that
  // replaces `Object.defineProperty` or a `Reflect` method changes no namespace or import.
  // Array methods stay the realm's, as in builtins.js.
  const { JSON, Object, Promise, Proxy, Reflect, SyntaxError, Symbol, TypeError } = globalThis
  const { boxGet, boxSet, closure, fetch, lockNamespace, newBox, performThen, resolve, source } = I
  const create = Object.create
  const defineOwn = Object.defineProperty
  const entries = Object.entries
  const isSame = Object.is
  const parse = JSON.parse
  const preventExtensions = Object.preventExtensions
  const reflectDefine = Reflect.defineProperty
  const reflectDelete = Reflect.deleteProperty
  const reflectDescriptor = Reflect.getOwnPropertyDescriptor
  const keysOf = Reflect.ownKeys
  const toStringTag = Symbol.toStringTag

  // [[Status]] (ECMA-262 16.2.1.5, Cyclic Module Records).
  const NEW = 0
  const LINKING = 1
  const LINKED = 2
  const EVALUATING = 3
  const EVALUATING_ASYNC = 4
  const EVALUATED = 5

  // JavaScript modules by the loader's key, and JSON modules apart, since a loader's keys
  // are opaque and reserve no prefix.
  const registry = create(null)
  const synthetic = create(null)
  const sources = create(null)
  class AbstractModuleSource {
    constructor() { throw new TypeError('AbstractModuleSource is abstract') }
    get [Symbol.toStringTag]() { return undefined }
  }
  const wasmPrototype = create(AbstractModuleSource.prototype)
  for (const type of ['json', 'bytes', 'text']) synthetic[type] = create(null)
  let asyncCount = 0

  const record = (key, template, meta) => {
    const m = create(null)
    m.key = key
    m.template = template
    m.meta = meta
    m.status = NEW
    m.requested = []
    m.env = undefined
    m.body = undefined
    m.namespace = undefined
    m.nsBox = undefined
    m.error = undefined
    m.hasError = false
    m.dfs = 0
    m.ancestor = 0
    m.cycleRoot = undefined
    m.asyncOrder = 0
    m.pending = 0
    m.parents = []
    m.capability = undefined
    return m
  }

  // Registers module `key` from its compiled top function and its entries, and makes its own
  // boxes: `undefined` for a `var`, uninitialized for the rest until it runs or links.
  // Returns its requests as `[specifier, type, unsupported]`.
  const register = (key, template, metaText) => {
    const meta = parse(metaText)
    const m = record(key, template, meta)
    const env = []
    for (const entry of meta.env) {
      const kind = entry[1]
      if (kind === 0 || kind === 2) env[entry[0]] = newBox()
      else if (kind === 1) env[entry[0]] = newBox(undefined)
    }
    m.env = env
    registry[key] = m
    return meta.requests
  }

  // Loads the graph of the module `specifier` names from `referrer` and links it: its key.
  // A failure forgets every module this call registered, even after a cycle. `added` holds
  // each as its table and key.
  const load = (specifier, referrer) => {
    const key = resolve(specifier, referrer)
    const added = []
    try {
      const queue = [key]
      while (queue.length > 0) {
        const k = queue.pop()
        if (registry[k] !== undefined) continue
        const compiled = fetch(k)
        const requests = register(k, compiled[0], compiled[1])
        added.push([registry, k])
        const keys = registry[k].requested
        for (let i = 0; i < requests.length; i++) {
          const r = requests[i]
          if (r[2]) throw new SyntaxError('unsupported import attribute')
          const dep = resolve(r[0], k)
          if (r[4]) keys[i] = defaultExport(dep, r[1], added, true)
          else if (r[1] === null) {
            keys[i] = dep
            queue.push(dep)
          } else keys[i] = defaultExport(dep, r[1], added)
        }
      }
      for (const e of added) {
        if (e[0] !== registry) continue
        const keys = registry[e[1]].requested
        for (let i = 0; i < keys.length; i++) {
          if (typeof keys[i] === 'string') keys[i] = registry[keys[i]]
        }
      }
      link(key)
    } catch (e) {
      for (const a of added) delete a[0][a[1]]
      throw e
    }
    return key
  }

  // The module type participates in the cache key, even for identical source bytes.
  const defaultExport = (key, type, added, sourcePhase = false) => {
    if (sourcePhase && type !== null) throw new SyntaxError('module has no source object')
    const cache = sourcePhase ? sources : synthetic[type]
    if (!cache) throw new TypeError(`unsupported module type '${type}'`)
    if (cache[key] !== undefined) return cache[key]
    const meta = { requests: [], imports: [], locals: [['default', 0]], indirect: [], stars: [], env: [], tla: false }
    const m = record(key, undefined, meta)
    const data = sourcePhase ? moduleSource(key) : source(key, type === 'bytes')
    m.env = [newBox(type === 'json' ? parse(data) : data)]
    m.status = EVALUATED
    cache[key] = m
    added.push([cache, key])
    return m
  }

  const moduleSource = key => {
    const bytes = source(key, true)
    if (bytes.length < 8 || bytes[0] !== 0 || bytes[1] !== 97 || bytes[2] !== 115 || bytes[3] !== 109)
      throw new SyntaxError('module has no source object')
    if (globalThis.WebAssembly) return new globalThis.WebAssembly.Module(bytes)
    // A host without a Wasm evaluator can still expose an opaque empty module.
    if (bytes.length !== 8 || bytes[4] !== 1 || bytes[5] || bytes[6] || bytes[7])
      throw new SyntaxError('unsupported module source')
    return create(wasmPrototype)
  }

  // ResolveExport (16.2.1.6.3): the module and declaration a name binds, `{ m, ns: true }`
  // for a namespace, null when nothing resolves, or 'ambiguous'.
  const resolveExport = (m, name, set) => {
    for (const s of set) if (s.m === m && s.name === name) return null
    set.push({ m, name })
    for (const e of m.meta.locals) if (e[0] === name) return { m, d: e[1], ns: false }
    for (const e of m.meta.indirect) {
      if (e[0] !== name) continue
      const dep = m.requested[e[1]]
      if (e[2] === null) return { m: dep, d: -1, ns: m.meta.requests[e[1]][3] ? 2 : 1 }
      return resolveExport(dep, e[2], set)
    }
    if (name === 'default') return null
    let star = null
    for (const r of m.meta.stars) {
      const res = resolveExport(m.requested[r], name, set)
      if (res === 'ambiguous') return res
      if (res === null) continue
      if (star === null) star = res
      else if (res.m !== star.m || res.d !== star.d || res.ns !== star.ns) return 'ambiguous'
    }
    return star
  }

  // GetExportedNames (16.2.1.6.2).
  const exportedNames = (m, set) => {
    if (set.includes(m)) return []
    set.push(m)
    const names = []
    for (const e of m.meta.locals) names.push(e[0])
    for (const e of m.meta.indirect) names.push(e[0])
    for (const r of m.meta.stars) {
      for (const n of exportedNames(m.requested[r], set)) {
        if (n !== 'default' && !names.includes(n)) names.push(n)
      }
    }
    return names
  }

  const linkError = (m, name, res) =>
    new SyntaxError(res === 'ambiguous'
      ? `ambiguous export '${name}' in module '${m.key}'`
      : `export '${name}' not found in module '${m.key}'`)

  const bindingBox = (res) => res.ns ? namespaceBox(res.m, res.ns === 2) : res.m.env[res.d]

  const namespaceBox = (m, deferred = false) => {
    const slot = deferred ? 'deferredBox' : 'nsBox'
    if (m[slot] === undefined) m[slot] = newBox(namespace(m, deferred))
    return m[slot]
  }

  // The traps of a namespace object (10.4.6), a Proxy over a non-extensible target that
  // holds the same keys, so the proxy invariants hold. The other internal methods are the
  // target's, which answers them as a namespace does. Each namespace has its own handler,
  // which closes over its bindings.
  const traps = (bindings, deferred) => {
    const binding = (k) => {
      if (typeof k !== 'string' || (deferred && k === 'then')) return undefined
      if (deferred) evaluateSync(deferred)
      return bindings[k]
    }
    const h = create(null)
    if (deferred) h.ownKeys = t => {
      evaluateSync(deferred)
      return keysOf(t)
    }
    h.get = (t, k) => {
      if (typeof k !== 'string') return t[k]
      const b = binding(k)
      return b === undefined ? undefined : boxGet(b, k)
    }
    h.set = () => false
    h.getOwnPropertyDescriptor = (t, k) => {
      if (typeof k !== 'string') return reflectDescriptor(t, k)
      const b = binding(k)
      if (b === undefined) return undefined
      return { value: boxGet(b, k), writable: true, enumerable: true, configurable: false }
    }
    // [[DefineOwnProperty]] reads the current descriptor first, so an uninitialized binding
    // throws before the descriptor is checked (10.4.6.6).
    h.defineProperty = (t, k, d) => {
      if (typeof k !== 'string') return reflectDefine(t, k, d)
      const b = binding(k)
      if (b === undefined) return false
      const v = boxGet(b, k)
      if (d.configurable === true || d.enumerable === false || d.writable === false) return false
      if ('get' in d || 'set' in d) return false
      if ('value' in d) return isSame(d.value, v)
      return true
    }
    h.deleteProperty = (t, k) => {
      if (typeof k !== 'string') return reflectDelete(t, k)
      return binding(k) === undefined
    }
    h.has = (t, k) => typeof k === 'string' ? binding(k) !== undefined : k in t
    return h
  }

  // GetModuleNamespace (16.2.1.10): made once, and stored before its bindings resolve, so
  // namespaces that re-export each other find each other.
  const namespace = (m, deferred = false) => {
    const slot = deferred ? 'deferredNamespace' : 'namespace'
    if (m[slot] !== undefined) return m[slot]
    const names = []
    for (const n of exportedNames(m, [])) {
      if (deferred && n === 'then') continue
      const res = resolveExport(m, n, [])
      if (res !== null && res !== 'ambiguous') names.push(n)
    }
    names.sort()
    const target = create(null)
    const bindings = create(null)
    for (const n of names) {
      defineOwn(target, n, { value: undefined, writable: true, enumerable: true, configurable: false })
    }
    defineOwn(target, toStringTag, { value: deferred ? 'Deferred Module' : 'Module' })
    preventExtensions(target)
    m[slot] = lockNamespace(new Proxy(target, traps(bindings, deferred && m)))
    for (const n of names) bindings[n] = bindingBox(resolveExport(m, n, []))
    return m[slot]
  }

  // InitializeEnvironment (16.2.1.6.4): binds the imports, `import.meta`, and the top-level
  // functions, and makes the body closure.
  const initialize = (m) => {
    for (const e of m.meta.indirect) {
      const res = resolveExport(m, e[0], [])
      if (res === null || res === 'ambiguous') throw linkError(m, e[0], res)
    }
    const env = m.env
    for (const e of m.meta.imports) {
      const dep = m.requested[e[1]]
      if (e[2] === null) {
        env[e[0]] = namespaceBox(dep, m.meta.requests[e[1]][3])
        continue
      }
      const res = resolveExport(dep, e[2], [])
      if (res === null || res === 'ambiguous') throw linkError(dep, e[2], res)
      env[e[0]] = bindingBox(res)
    }
    for (const entry of m.meta.env) {
      if (entry[1] === 4) {
        const meta = create(null)
        meta.url = m.key
        env[entry[0]] = newBox(meta)
      }
    }
    for (const entry of m.meta.env) {
      if (entry[1] === 2) boxSet(env[entry[0]], closure(m.template, env, entry[2]))
    }
    m.body = closure(m.template, env, -1)
  }

  // InnerModuleLinking (16.2.1.5.1.1).
  const innerLink = (m, stack, index) => {
    if (m.status !== NEW) return index
    m.status = LINKING
    m.dfs = index
    m.ancestor = index
    index++
    stack.push(m)
    for (const r of m.requested) {
      index = innerLink(r, stack, index)
      if (r.status === LINKING && r.ancestor < m.ancestor) m.ancestor = r.ancestor
    }
    initialize(m)
    if (m.ancestor === m.dfs) {
      let done = false
      while (!done) {
        const t = stack.pop()
        t.status = LINKED
        done = t === m
      }
    }
    return index
  }

  // Link (16.2.1.5.1): on failure every module this call reached returns to new.
  const link = (key) => {
    const stack = []
    try {
      innerLink(registry[key], stack, 0)
    } catch (e) {
      for (const m of stack) {
        m.status = NEW
        m.body = undefined
      }
      throw e
    }
  }

  const newCapability = () => {
    const c = create(null)
    c.promise = new Promise((resolve, reject) => {
      c.resolve = resolve
      c.reject = reject
    })
    return c
  }

  // Evaluate (16.2.1.5.3): the promise of the evaluation of record `m`'s cycle root.
  const evaluate = (start) => {
    let m = start
    if (m.status === EVALUATING_ASYNC || m.status === EVALUATED) {
      if (m.cycleRoot !== undefined) m = m.cycleRoot
    }
    if (m.capability !== undefined) return m.capability.promise
    const c = newCapability()
    m.capability = c
    const stack = []
    try {
      innerEvaluate(m, stack, 0)
    } catch (e) {
      for (const t of stack) {
        t.status = EVALUATED
        t.hasError = true
        t.error = e
      }
      c.reject(e)
      return c.promise
    }
    if (m.asyncOrder <= 0) c.resolve(undefined)
    return c.promise
  }

  // A deferred edge waits for its async dependencies but leaves sync bodies untouched.
  const asyncDeps = root => {
    const deps = []
    const stack = [root]
    const seen = []
    while (stack.length) {
      const m = stack.pop()
      if (seen.includes(m)) continue
      seen.push(m)
      if (m.meta.tla) deps.push(m)
      else for (let i = m.requested.length - 1; i >= 0; i--) stack.push(m.requested[i])
    }
    return deps
  }

  const evaluateSync = m => {
    if (m.hasError) throw m.error
    if (m.status === EVALUATED) return
    // ReadyForSyncExecution checks the entire graph before any dependency can run.
    const pending = [m]
    const seen = []
    while (pending.length) {
      const dep = pending.pop()
      if (dep.status === EVALUATED || seen.includes(dep)) continue
      if (dep.status !== LINKED || dep.meta.tla) throw new TypeError('module is not ready')
      seen.push(dep)
      for (const child of dep.requested) pending.push(child)
    }
    const stack = []
    try {
      innerEvaluate(m, stack, 0)
    } catch (e) {
      for (const t of stack) {
        t.status = EVALUATED
        t.hasError = true
        t.error = e
      }
      throw e
    }
  }

  // InnerModuleEvaluation (16.2.1.5.3.1).
  const innerEvaluate = (m, stack, index) => {
    if (m.status === EVALUATING_ASYNC || m.status === EVALUATED) {
      if (m.hasError) throw m.error
      return index
    }
    if (m.status === EVALUATING) return index
    m.status = EVALUATING
    m.dfs = index
    m.ancestor = index
    m.pending = 0
    index++
    stack.push(m)
    const dependencies = []
    for (let i = 0; i < m.requested.length; i++) {
      const r = m.requested[i]
      if (m.meta.requests[i][3]) {
        for (const dep of asyncDeps(r)) dependencies.push(dep)
      } else dependencies.push(r)
    }
    for (let r of dependencies) {
      index = innerEvaluate(r, stack, index)
      if (r.status === EVALUATING) {
        if (r.ancestor < m.ancestor) m.ancestor = r.ancestor
      } else {
        if (r.cycleRoot !== undefined) r = r.cycleRoot
        if (r.hasError) throw r.error
      }
      if (r.asyncOrder > 0) {
        m.pending++
        r.parents.push(m)
      }
    }
    if (m.pending > 0 || m.meta.tla) {
      m.asyncOrder = ++asyncCount
      if (m.pending === 0) executeAsync(m)
    } else run(m)
    if (m.ancestor === m.dfs) {
      let done = false
      while (!done) {
        const t = stack.pop()
        t.status = t.asyncOrder === 0 ? EVALUATED : EVALUATING_ASYNC
        t.cycleRoot = m
        done = t === m
      }
    }
    return index
  }

  // Runs a module's body with `this` undefined (ECMA-262 9.1.1.5.4, GetThisBinding).
  const run = (m) => {
    const body = m.body
    return body()
  }

  // ExecuteAsyncModule (16.2.1.5.3.2).
  const executeAsync = (m) => {
    performThen(run(m), () => asyncFulfilled(m), (e) => asyncRejected(m, e))
  }

  // GatherAvailableAncestors (16.2.1.5.3.3). A parent that failed while its evaluation was
  // still on the stack has no cycle root (16.2.1.5.3, step 10), and counts as failed.
  const gather = (m, list) => {
    for (const p of m.parents) {
      const failed = p.cycleRoot === undefined ? p.hasError : p.cycleRoot.hasError
      if (list.includes(p) || failed) continue
      p.pending--
      if (p.pending === 0) {
        list.push(p)
        if (!p.meta.tla) gather(p, list)
      }
    }
  }

  // AsyncModuleExecutionFulfilled (16.2.1.5.3.4).
  const asyncFulfilled = (m) => {
    if (m.status === EVALUATED) return
    m.asyncOrder = -1
    m.status = EVALUATED
    if (m.capability !== undefined) m.capability.resolve(undefined)
    const list = []
    gather(m, list)
    list.sort((a, b) => a.asyncOrder - b.asyncOrder)
    for (const x of list) {
      if (x.status === EVALUATED) continue
      if (x.meta.tla) {
        executeAsync(x)
        continue
      }
      try {
        run(x)
      } catch (e) {
        asyncRejected(x, e)
        continue
      }
      x.asyncOrder = -1
      x.status = EVALUATED
      if (x.capability !== undefined) x.capability.resolve(undefined)
    }
  }

  // AsyncModuleExecutionRejected (16.2.1.5.3.5).
  const asyncRejected = (m, error) => {
    if (m.status === EVALUATED) return
    m.error = error
    m.hasError = true
    m.status = EVALUATED
    m.asyncOrder = -1
    if (m.capability !== undefined) m.capability.reject(error)
    for (const p of m.parents) asyncRejected(p, error)
  }

  // EvaluateImportCall (13.3.10.2) and ContinueDynamicImport (16.2.1.10.1): loads, links,
  // and evaluates the graph at once, then settles with the namespace.
  const importCall = (specifier, options, referrer, phase) => {
    const c = newCapability()
    try {
      const name = `${specifier}`
      let type = null
      if (options !== undefined) {
        if (typeof options !== 'object' && typeof options !== 'function' || options === null) {
          throw new TypeError('options must be an object')
        }
        const attributes = options.with
        if (attributes !== undefined) {
          if (typeof attributes !== 'object' && typeof attributes !== 'function' || attributes === null) {
            throw new TypeError('options.with must be an object')
          }
          let unsupported = false
          for (const entry of entries(attributes)) {
            if (typeof entry[1] !== 'string') throw new TypeError('import attribute values must be strings')
            if (entry[0] === 'type') type = entry[1]
            else unsupported = true
          }
          if (unsupported) throw new SyntaxError('unsupported import attribute')
        }
      }
      // The graph loads in a later job, as LoadRequestedModules settles its promise, so a
      // module that imports one later in its own graph runs first (verify-dfs.js).
      const start = newCapability()
      start.resolve(undefined)
      performThen(start.promise, () => continueImport(c, name, type, referrer, phase), undefined)
    } catch (e) {
      c.reject(e)
    }
    return c.promise
  }

  const continueImport = (c, name, type, referrer, phase) => {
    try {
      if (phase === 5) {
        const m = defaultExport(resolve(name, referrer), type, [], true)
        return c.resolve(boxGet(m.env[0]))
      }
      let m
      if (type === null) m = registry[load(name, referrer)]
      else m = defaultExport(resolve(name, referrer), type, [])
      if (phase === 4) {
        const deps = asyncDeps(m)
        let remaining = deps.length
        if (!remaining) c.resolve(namespace(m, true))
        for (const dep of deps) performThen(evaluate(dep), () => {
          if (--remaining === 0) c.resolve(namespace(m, true))
        }, c.reject)
      } else performThen(evaluate(m), () => c.resolve(namespace(m)), c.reject)
    } catch (e) {
      c.reject(e)
    }
  }

  I.modules = (op, operand, options, referrer) => {
    if (op === 0) return load(operand, null)
    if (op === 1) return evaluate(registry[operand])
    if (op === 2) return namespace(registry[operand])
    return importCall(operand, options, referrer, op)
  }
  I.modules.initialize = initializeModules
  I.modules.AbstractModuleSource = AbstractModuleSource
})(__intrinsics)
