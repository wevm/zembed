/** Rebuild a deterministic cell after a restart from its stored answers. @module */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()

// The harness keeps answers, not snapshots. The same seed and answers rebuild the cell.
const source = `
  const id = Math.random().toString(36).slice(2, 8)
  const version = await tools.version()
  const ok = await tools.approve(version)
  text(ok ? \`ship \${version} \${id}\` : 'hold')`
const deterministic = { seed: 7, startedAt: Date.UTC(2026, 11, 15) }

// The first process answers `version`, stores the answers and stops.
const first = sandbox.js.spawn(source, { deterministic, id: 'release-1' })
first.resolve({ id: 1, value: '1.4.0' })
const stored = JSON.stringify(first.takeAnswers())
first.close()

// The next process replays them under the run's id and waits on `approve` again.
const cell = sandbox.js.spawn(source, {
  answers: JSON.parse(stored),
  deterministic,
  id: 'release-1',
})
try {
  console.log(cell.state.pending)
  // [{ id: 2, input: '1.4.0', name: 'approve', operationId: 'release-1/2', type: 'tool' }]
  console.log(cell.resolve({ id: 2, value: true }).events) // [{ text: 'ship 1.4.0 tj1ffa', type: 'text' }]
} finally {
  cell.close()
}
