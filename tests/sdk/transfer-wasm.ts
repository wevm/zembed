/** @module Exchange a JavaScript wait through the TypeScript SDK on Wasm. */
import * as assert from 'node:assert/strict'
import * as fs from 'node:fs'
import { Os, type State } from '../../bindings/ts/dist/lite/index.js'
import { javascript } from '../../bindings/ts/dist/programs/index.js'

function waiting(state: State, options: { fresh: boolean; id: number }) {
  const { fresh, id } = options
  const name = id === 1 ? 'calculate' : 'read'
  const call = { id, input: null, name, omitted: true, type: 'tool' }
  assert.deepEqual(state, { events: fresh ? [call] : [], pending: [call], status: 'waiting' })
}

const [mode, value, current] = process.argv.slice(2)
const start = mode === 'start'
const finish = mode === 'finish'
await using os = await Os.create({ limits: { fuel: 100_000 }, programs: [javascript()] })
const cell = start
  ? os.js.spawn({ source: value! })
  : os.js.restore({ snapshot: fs.readFileSync(0) })
try {
  waiting(cell.state, { fresh: start, id: finish ? 2 : 1 })
  if (mode === 'inspect') {
    const result = cell.reject({ id: 1, message: 'uncertain' })
    assert.equal(result.status, 'failed')
    assert.deepEqual(result.pending, [])
    assert.deepEqual(result.events, [])
    assert.equal(result.error.message, 'Error: uncertain')
    fs.writeSync(1, result.error.message.slice('Error: '.length))
  } else {
    if (!start && !finish) {
      const state = cell.resolve({ id: 1, value: value! })
      waiting(state, { fresh: true, id: 2 })
    }
    if (start || mode === 'deliver') {
      const snapshot = cell.snapshot()
      fs.writeFileSync(1, snapshot)
      if (start && process.env.TRANSFER_LIVE === '1') {
        fs.writeSync(2, `${snapshot.length}\n`)
        process.stdin.resume()
        await new Promise<void>((resolve) => process.stdin.once('end', resolve))
        assert.fail('Expected SIGKILL.')
      }
    } else {
      const state = cell.resolve({ id: 2, value: (finish ? value : current)! })
      assert.equal(state.status, 'done')
      assert.deepEqual(state.pending, [])
      assert.equal(state.events.length, 1)
      const event = state.events[0]
      assert.ok(event?.type === 'text')
      fs.writeSync(1, event.text)
    }
  }
} finally {
  cell.close()
}
