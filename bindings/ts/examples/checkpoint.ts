/** Resume an order when its freight quote arrives. @module */
import { Runtime } from 'zembed'

await using runtime = await Runtime.create()
using order = runtime.js.spawn(`
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`)

const { id } = (await order.next())!.pending[0]!
const checkpoint = await order.checkpoint()

using resumed = runtime.js.restore({ checkpoint, replies: [{ id, value: 7 }] })
await resumed.next()

const result = resumed.result
if (result?.status === 'ok') console.log(result.value) // 55
