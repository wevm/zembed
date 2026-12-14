/**
 * Run a cell with one tool, then resume a separate cell from a snapshot.
 * @module
 */
import { Os } from 'zembed'
import { javascript } from 'zembed/programs'

await using os = await Os.create({
  limits: { fuel: 10_000_000 },
  programs: [javascript({ tools: { greet: (name) => `Hello, ${name}!` }, typescript: true })],
})

const result = await os.js.exec({ source: `text(await tools.greet('Ada'))` })

console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]

// Save a waiting cell and answer its original call without dispatching it twice.
const cell = os.js.spawn({
  allTools: ['lookup'],
  language: 'ts',
  source: `const n: number = await tools[ALL_TOOLS[0]](); text(n)`,
})

const snapshot = (() => {
  try {
    return cell.snapshot()
  } finally {
    cell.close()
  }
})()

const restored = os.js.restore({ snapshot })
try {
  const call = restored.state.pending[0]
  if (!call) throw new Error('Expected a pending call.')

  const answer = restored.resolve({ id: call.id, value: 42 })
  console.log(JSON.stringify(answer))
} finally {
  restored.close()
}

// Keep a TypeScript closure alive for the next JavaScript turn.
const session = os.js.session.create()
const unsubscribe = session.on('text', (event) => console.log(event.text))

try {
  await session.exec({ language: 'ts', source: 'let n: number = 41; globalThis.next = () => ++n' })
  const next = await session.exec({ source: 'text(next())' })

  console.log(next.output)
} finally {
  unsubscribe()
  session.close()
}
