// Resume an order when its freight quote arrives.
import Zembed

let sandbox = try await Sandbox.create()
let id: UInt32
let checkpoint: [UInt8]
do {
  let order = try sandbox.js.spawn("""
    const subtotal = 48
    return subtotal + await tools.freight('Lisbon')
    """)
  id = try await order.next()!.pending[0].id
  checkpoint = try order.checkpoint()
}

let resumed = try sandbox.js.restore(checkpoint: checkpoint, replies: [.resolve(id, 7)])
_ = try await resumed.next()

let result = try resumed.result()!.get()
precondition(result.value == 55)
