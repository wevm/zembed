// Let a script fetch a price through one registered transport, then replay its receipt. Fetch
// needs an xcframework built with `ZEMBED_IMAGE=web blood/tools/host.sh swift`, as Rust needs its
// `web` feature.
import Foundation
import Zembed

// Counts transport calls across the concurrent tasks that run them.
final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func add() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

let sent = Counter()
let runtime = try await Runtime.create(
  Create(
    store: try Store.memory(),
    tools: [
      javascript(JavaScriptOptions(lib: [.web])),
      // A local transport. A real one sends the request with an HTTP client.
      network { _ in
        sent.add()
        return Response(status: 200, body: Array("21".utf8))
      },
    ],
    permissions: Permissions(net: ["api.example.org"])))

// Each hop, including every redirect, passes the grant before the transport sees it.
let job = """
  const price = await (await fetch('https://api.example.org/price')).text()
  2 * Number(price)
  """
let run = try await runtime.js.exec(job, Exec(id: "quote-1"))
precondition(run.value == 42)
print(run.value!)

// A rerun under the same name reads the saved reply from the store.
_ = try await runtime.js.exec(job, Exec(id: "quote-1"))
precondition(sent.value == 1)

// Only a reply an earlier owner lost waits for reconciliation, and this store holds none.
let lost = try runtime.net.uncertain()
precondition(lost.isEmpty)
