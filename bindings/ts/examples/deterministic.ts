/** Replay a seeded cell with the same answer and get the same release note. @module */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The note's time and id come from the seed, not the machine, so a replay repeats them.
const release = () => {
  const cell = sandbox.js.spawn(
    `
    const id = Math.random().toString(36).slice(2, 8)
    const version: string = await tools.version()
    text(\`\${version} \${id} \${new Date().toISOString()}\`)`,
    {
      deterministic: { seed: 7, startedAt: Date.UTC(2026, 11, 15) },
      language: 'ts',
    },
  )
  try {
    const [call] = cell.state.pending
    if (!call) throw new Error('Expected the version call.')
    const state = cell.resolve({ id: call.id, now: Date.UTC(2026, 11, 15, 9, 30), value: '1.4.0' })
    return state.events[0]
  } finally {
    cell.close()
  }
}

console.log(release()) // { text: '1.4.0 tj1ffa 2026-12-15T09:30:00.000Z', type: 'text' }
console.log(JSON.stringify(release()) === JSON.stringify(release())) // true
