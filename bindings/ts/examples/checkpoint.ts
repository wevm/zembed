/** Resume an order when its freight quote arrives. @module */
import { Sandbox } from 'zembed'

await using sandbox = await Sandbox.create()
using order = sandbox.js.spawn(`
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`)

const { id } = (await order.next())!.pending[0]!
const checkpoint = await order.checkpoint()

using resumed = sandbox.js.restore({ checkpoint, replies: [{ id, value: 7 }] })
await resumed.next()

const result = resumed.result
if (result?.status === 'ok') console.log(result.value) // 55
