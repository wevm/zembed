/** @module Check timer promises, cancellation and event listeners. */

export function events(check) {
  check(`const timers = require('timers')
    const promises = require('timers/promises')
    const d = Object.getOwnPropertyDescriptor(timers, 'promises')
    text([timers.promises === promises, (await import('node:timers')).promises === promises,
      typeof d?.get, typeof d?.set, d?.enumerable, d?.configurable])`,
    '[true,true,"function","undefined",true,true]')
  check(`const { setTimeout } = require('timers/promises')
    const signal = AbortSignal.abort('stop')
    try { await setTimeout(1, 'late', {signal}) } catch (e) { text([e.name, e.code, e.cause]) }`,
    '["AbortError","ABORT_ERR","stop"]')
  check(`const { once, EventEmitter } = require('events')
    const ee = new EventEmitter()
    const result = once(ee, 'myevent')
    ee.emit('myevent', 42)
    text([await result, ee.listenerCount('error'), ee.listenerCount('myevent')])`, '[[42],0,0]')
}
