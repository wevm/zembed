/**
 * Run a cell with one tool, then resume a separate cell from a snapshot.
 * @module
 */
// Run a cell with one tool.
import { Runtime } from 'zembed'

const runtime = await Runtime.create({
  lib: ['node'],
  limits: { maxChecks: 1000 },
  sandbox: {},
  tools: { greet: (name) => `Hello, ${name}!` },
})
const result = await runtime.run({ source: `text(await tools.greet('Ada'))` })
console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]

// Save a waiting cell and answer its original call without dispatching it twice.
const typed = await Runtime.create({ typescript: true })
const cell = typed.start({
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
