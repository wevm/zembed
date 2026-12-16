/** Replay a seeded cell from its answers and get the same release note. @module */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The note's id comes from the seed and its time from the clock, which the answers record.
const source = `
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  await tools.publish(\`\${version} \${id} \${new Date().toISOString()}\`)`
const deterministic = { seed: 7, startedAt: Date.UTC(2026, 11, 15) }

const first = sandbox.js.spawn(source, { deterministic })
const note = first.resolve({ id: 1, value: '1.4.0' }).pending[0]?.input
const answers = first.takeAnswers()
first.close()

// The replay reads the recorded clock, so it publishes the same note.
const again = sandbox.js.spawn(source, { answers, deterministic })
try {
  console.log(String(note).slice(0, 12)) // 1.4.0 tj1ffa
  console.log(again.state.pending[0]?.input === note) // true
} finally {
  again.close()
}
