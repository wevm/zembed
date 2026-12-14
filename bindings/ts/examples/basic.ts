/**
 * Run a cell with one program, then resume a separate cell from a snapshot.
 * @module
 */
import { Sandbox } from 'zembed'
import { javascript, program } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  limits: { fuel: 10_000_000 },
  programs: [
    javascript({ typescript: true }),
    program({ actions: { greet: (name: string) => `Hello, ${name}!` }, name: 'welcome' }),
  ],
})

const result = await sandbox.js.exec({ source: `text(await sandbox.welcome.greet('Ada'))` })

console.log(result.output) // [{ type: 'text', text: 'Hello, Ada!' }]

// Save a waiting cell and answer its original call without dispatching it twice.
const cell = sandbox.js.spawn({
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
  await session.exec({ language: 'ts', source: 'let n: number = 41; globalThis.next = () => ++n' })
  const next = await session.exec({ source: 'text(next())' })

  console.log(next.output)
} finally {
  unsubscribe()
  session.close()
}
