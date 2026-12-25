/** Replay a seeded cell from its answers and get the same release note. @module */
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()

// The note's id comes from the seed and its time from the clock, which the answers record.
const source = `
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  await tools.publish(\`\${version} \${id} \${new Date().toISOString()}\`)`
const deterministic = { seed: 7, startedAt: Date.UTC(2026, 11, 15) }

const first = runtime.js.spawn(source, { deterministic, id: 'release-1' })
const { pending } = first.resolve({ id: 1, value: '1.4.0' })
const note = pending.find((call) => call.type === 'tool')?.input
const answers = first.takeAnswers()
first.close()

// The replay reads the recorded clock, so it publishes the same note.
const again = runtime.js.spawn(source, { answers, deterministic, id: 'release-1' })
try {
  console.log(String(note).slice(0, 12)) // 1.4.0 tj1ffa
  const replayed = again.state.pending.find((call) => call.type === 'tool')
  console.log(replayed?.input === note) // true
} finally {
  again.close()
}
