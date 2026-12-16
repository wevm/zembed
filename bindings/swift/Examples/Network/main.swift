// Let a script fetch a price through one registered transport. Fetch needs an xcframework
// built with `zig build swift -Dlib=web`, as Rust needs its `web` feature.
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
let sandbox = try Sandbox.create(
  Create(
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
let run = try await sandbox.js.exec(
  """
  const price = await (await fetch('https://api.example.org/price')).text()
  2 * Number(price)
  """)
precondition(run.value == 42)
precondition(sent.value == 1)
print(run.value!)
