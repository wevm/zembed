/**
 * Run a cell with one tool, then resume a separate cell from a snapshot.
 * @module
 */
// Run a cell with one tool.
import { Runtime } from 'zembed'

const runtime = await Runtime.create({
  limits: { maxChecks: 1000 },
  tools: { greet: (name) => `Hello, ${name}!` },
})
const result = await runtime.exec({ source: `text(await tools.greet('Ada'))` })
console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]

// Save a waiting cell and answer its original call without dispatching it twice.
const typed = await Runtime.create({ typescript: true })
const cell = typed.spawn({
  allTools: ['lookup'],
  language: 'ts',
  source: `const n: number = await tools[ALL_TOOLS[0]](); text(n)`,
})
const snapshot = cell.snapshot()
cell.close()
const restored = typed.restore({ snapshot })
try {
  const call = restored.state.pending[0]
  if (!call) throw new Error('Expected a pending call.')
  console.log(JSON.stringify(restored.resolve({ id: call.id, value: 42 })))
} finally {
  restored.close()
}

// Keep a TypeScript closure alive for the next JavaScript turn.
const session = typed.sessions.open()
try {
  await session.exec({ language: 'ts', source: 'let n: number = 41; globalThis.next = () => ++n' })
  console.log((await session.exec({ source: 'text(next())' })).output)
} finally {
  session.close()
}
