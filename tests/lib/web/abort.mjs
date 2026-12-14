/** @module Check abort reasons and event delivery. */

export function abort(check) {
  check(`const controller = new AbortController()
    const events = []
    controller.signal.addEventListener('abort', () => events.push(controller.signal.reason))
    controller.abort('first')
    controller.abort('second')
    text([controller.signal.aborted, events, controller.signal.reason])`,
    '[true,["first"],"first"]')
}
