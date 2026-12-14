// The test262 host schedules agents at blocking calls. A turn advances the virtual
// clock to the next deadline only after all runnable agents have parked or returned.
(function (transfer, installPark, canBlock) {
  const workers = []
  const reports = []
  const timers = []
  let now = 0, current = 0
  // The call after transfer is a fuel boundary, before changing the active id.
  const reset = () => { current = 0 }
  const run = (id, f) => {
    current = id
    transfer(id, f)
    reset()
  }
  const schedule = (f, ms) => {
    const due = now + Math.max(0, +ms || 0)
    let i = timers.length
    while (i && timers[i - 1].due > due) i--
    timers.splice(i, 0, { due, f })
  }
  const tick = () => {
    if (!timers.length) return false
    const task = timers.shift()
    now = Math.max(now, task.due)
    task.f()
    return true
  }
  const poll = () => {
    const id = current
    if (!id) {
      if (timers.length && timers[0].due <= now + 1) tick()
      return
    }
    schedule(() => run(id), 1)
    transfer(0)
    reset()
    current = id
  }
  installPark(enqueue => {
    const id = current
    let result
    enqueue(value => {
      result = value
      if (id) schedule(() => run(id), 0)
    })
    while (!result) {
      if (id) transfer(0)
      else if (!tick()) throw new Error('no runnable agent')
    }
    return result
  }, poll, canBlock)
  const sleep = ms => {
    const end = now + Math.max(0, +ms || 0)
    while (timers.length && timers[0].due <= end) tick()
    now = Math.max(end, now)
  }
  const monotonicNow = () => now
  globalThis.setTimeout = (f, delay) => schedule(f, Math.max(1, delay || 0))
  Object.assign($262.agent, {
    start(source) {
      const realm = $262.createRealm()
      const worker = { id: workers.length + 1 }
      workers.push(worker)
      realm.global.setTimeout = globalThis.setTimeout
      realm.global.$262 = { agent: {
        monotonicNow, sleep,
        receiveBroadcast(f) { worker.receive = f },
        report(value) { reports.push(String(value)) },
        leaving() { worker.receive = null },
      } }
      run(worker.id, () => realm.evalScript(source))
    },
    broadcast(buffer, value) {
      for (const worker of workers) {
        const f = worker.receive
        if (f) run(worker.id, () => f(buffer, value))
      }
    },
    getReport() { return reports.length ? reports.shift() : null },
    monotonicNow, sleep,
  })
  return tick
})
