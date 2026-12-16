/**
 * Run a cell with one tool, then resume a separate cell from a snapshot.
 * @module
 */
import { Sandbox } from 'zembed'
import { javascript, tool } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  limits: { fuel: 10_000_000 },
  tools: [
    javascript({ typescript: true }),
    tool({ actions: { greet: (name: string) => `Hello, ${name}!` }, name: 'welcome' }),
  ],
})

const result = await sandbox.js.exec(`return await tools.welcome.greet('Ada')`)
if (result.status !== 'ok') throw new Error(`The cell ended ${result.status}.`)

console.log(result.value) // 'Hello, Ada!'

// Save a waiting cell and answer its original call without dispatching it twice.
const cell = sandbox.js.spawn(`const n: number = await tools[ALL_TOOLS[0]](); text(n)`, {
  allTools: ['lookup'],
})

const snapshot = (() => {
  try {
    return cell.snapshot()
  } finally {
    cell.close()
  }
})()

const restored = sandbox.js.restore({ snapshot })
try {
  const call = restored.state.pending[0]
  if (!call) throw new Error('Expected a pending call.')

  const answer = restored.resolve({ id: call.id, value: 42 })
  console.log(JSON.stringify(answer))
} finally {
  restored.close()
}

// Keep a TypeScript closure alive for the next JavaScript turn.
const session = sandbox.js.session.create()
const unsubscribe = session.on('text', (event) => console.log(event.text))

try {
  await session.exec('let n: number = 41; globalThis.next = () => ++n')
  const next = await session.exec('text(next()); console.log("counted")')

  // [{ text: '42', type: 'text' }] [{ level: 'log', text: 'counted' }]
  console.log(next.output, next.logs)
} finally {
  unsubscribe()
  session.close()
}
