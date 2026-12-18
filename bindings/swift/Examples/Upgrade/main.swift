// Quote an order again when another release wrote its checkpoint.
import Zembed

let sandbox = try await Sandbox.create()
let order = """
  const subtotal = 48
  return subtotal + await tools.freight('Lisbon')
  """
var checkpoint: [UInt8]
do {
  let saved = try sandbox.js.spawn(order)
  _ = try await saved.next()
  checkpoint = try saved.checkpoint()
}
// The format byte the previous release wrote.
checkpoint[3] = UInt8(ascii: "4")

let resumed: Cell
do {
  resumed = try sandbox.js.restore(checkpoint: checkpoint)
} catch HostError.incompatible(let reason) where reason == .format {
  print(reason)  // format
  resumed = try sandbox.js.spawn(order)
}
let id = try await resumed.next()!.pending[0].id
_ = try resumed.resolve(id, 7)
_ = try await resumed.next()

let result = try resumed.result()!.get()
precondition(result.value == 55)
