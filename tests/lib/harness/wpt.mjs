/** @module Run synchronous and promise WPT callbacks in the guest. */
import * as fs from 'node:fs'

export let callbacks = 0

// Run promise tests serially and count completions, not registrations.
export function wpt(check, name, count) {
  const file = new URL(`../fixtures/wpt/${name}.any.js`, import.meta.url)
  const source = `// ${name}
    let completed = 0
    const failures = []
    const pending = []
    function promise_test(run, title) { pending.push([run, title]) }
    function test(run, title) {
      try { run() } catch (error) { failures.push([title, error.message]) }
      completed++
    }
    function assert_equals(actual, expected) {
      if (!Object.is(actual, expected)) throw Error(JSON.stringify({actual, expected}))
    }
    function assert_true(value) { assert_equals(value, true) }
    function assert_false(value) { assert_equals(value, false) }
    function assert_array_equals(actual, expected) {
      assert_true(Array.isArray(actual) || ArrayBuffer.isView(actual))
      assert_equals(actual.length, expected.length)
      for (let i = 0; i < expected.length; i++) {
        assert_equals(i in actual, i in expected)
        assert_equals(actual[i], expected[i])
      }
    }
    function assert_equals_typed_array(actual, expected) {
      assert_equals(actual.constructor, expected.constructor)
      assert_array_equals(actual, expected)
    }
    function assert_throws_js(type, run) {
      try { run() } catch (error) { assert_equals(error.constructor, type); return }
      throw Error('Missing ' + type.name)
    }
    ${fs.readFileSync(file, 'utf8')}
    for (const [run, title] of pending) {
      try { await run() } catch (error) { failures.push([title, error.message]) }
      completed++
    }
    text([completed, failures])`
  const text = JSON.stringify([count, []])
  check(source, text)
  callbacks += count
}
