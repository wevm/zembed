// Quote a parcel without sending the order or the sandbox to the carrier.
import Zembed

let sandbox = try await Sandbox.create(Create(tools: [sh(), python()]))
let order = try sandbox.sh.spawn("""
  python -c 'print(48 + int(tools.freight("Lisbon")))'
  """)

while let state = try await order.next() {
  let call = state.pending[0]
  if case .tool(let id, "freight", .string("Lisbon"), _, _) = call {
    try order.resolve(id, "7")
  } else {
    try order.reject(call.id, "No quote")
  }
}

let result = try order.result()!.get()
precondition(result.value?["stdout"] == "55\n")
