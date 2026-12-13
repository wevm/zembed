/**
 * Runs a TypeScript cell with one host tool and an initial stored value.
 * @module
 */
import { Runtime } from 'zembed'

const runtime = await Runtime.create({ typescript: true })
const result = await runtime.run({
  language: 'ts',
  source: `
    const greeting: string = await tools.greet(load('name'))
    store('greeting', greeting)
    text(greeting)
  `,
  stored: { name: 'Ada' },
  tools: { greet: (name) => `Hello, ${name}!` },
})
console.log(JSON.stringify(result))

// Save a waiting cell and answer its original call without dispatching it twice.
const cell = runtime.start({ source: `text(await tools.lookup())` })
const snapshot = cell.snapshot()
cell.close()
const restored = runtime.restore({ snapshot })
try {
  const call = restored.state.pending[0]
  if (!call) throw new Error('Expected a pending call.')
  console.log(JSON.stringify(restored.resolve({ id: call.id, value: 42 })))
} finally {
  restored.close()
}
