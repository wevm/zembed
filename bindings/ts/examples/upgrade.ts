/** Quote an order again when another release wrote its checkpoint. @module */
import { Errors, Runtime } from 'zembed'

await using runtime = await Runtime.create()
const order = `
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')`
using saved = runtime.js.spawn(order)
await saved.next()
const checkpoint = await saved.checkpoint()
checkpoint[3] = 0x34 // The format byte the previous release wrote.

using resumed = (() => {
  try {
    return runtime.js.restore({ checkpoint })
  } catch (error) {
    if (!(error instanceof Errors.IncompatibleError)) throw error
    console.log(error.reason) // format
    return runtime.js.spawn(order)
  }
})()
const { id } = (await resumed.next())!.pending[0]!
resumed.resolve({ id, value: 7 })
await resumed.next()

const result = resumed.result
if (result?.status === 'ok') console.log(result.value) // 55
