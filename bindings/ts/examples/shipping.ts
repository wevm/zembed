/** Quote a parcel without sending the order or the sandbox to the carrier. @module */
import { Sandbox } from 'zembed'
import { python, sh } from 'zembed/tools'

await using sandbox = await Sandbox.create({ tools: [sh(), python()] })
using order = sandbox.sh.spawn(`
  python -c 'print(48 + int(tools.freight("Lisbon")))'`)

for await (const state of order) {
  const call = state.pending[0]!
  if (call.type === 'tool' && call.name === 'freight' && call.input === 'Lisbon')
    order.resolve({ id: call.id, value: '7' })
  else order.reject({ id: call.id, message: 'No quote' })
}

console.log(order.result?.value?.stdout.trim()) // 55
