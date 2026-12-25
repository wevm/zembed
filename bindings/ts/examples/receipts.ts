/** Apply each backend change once, keyed on the operation ID of the guest call that made it. @module */
import { Runtime } from 'zembed'
import { fs, javascript } from 'zembed/tools'

const invoices = new Map<string, Uint8Array>()
const receipts = new Set<string>()
const missing = () => {
  throw Object.assign(new Error('ENOENT'), { code: 'ENOENT' })
}

await using runtime = await Runtime.create({
  tools: [
    javascript({ lib: ['node'] }),
    fs({
      backend: {
        list: () => [],
        read: (path) => invoices.get(path) ?? missing(),
        stat: (path) => (path === '/' ? { size: 0, type: 'directory' } : missing()),
        // A replay sends a change again under the same ID, so its receipt answers it.
        write(path, data, { operationId }) {
          if (receipts.has(`${operationId} ${path}`)) return
          receipts.add(`${operationId} ${path}`)
          invoices.set(path, data)
        },
      },
    }),
  ],
})

const cell = runtime.js.spawn(`require('node:fs').writeFileSync('invoice', 'paid')`, {
  id: 'turn-7',
})
console.log([...receipts]) // [ 'turn-7#1 /invoice' ]
cell.close()
