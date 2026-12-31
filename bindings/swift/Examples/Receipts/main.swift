// Apply each backend change once, keyed on the operation ID of the guest call that made it. Node's
// fs needs an xcframework built with `ZEMBED_IMAGE=node blood/tools/host.sh swift`, as Rust needs
// its `node` feature.
import Foundation
import Zembed

/// Invoices by path, and a receipt per change's operation ID and path.
final class Ledger: Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var invoices: [String: [UInt8]] = [:]
  private var kept: Set<String> = []
  var receipts: Set<String> { lock.withLock { kept } }

  func read(_ path: String) throws -> [UInt8] {
    try lock.withLock {
      guard let data = invoices[path] else { throw BackendError.notFound }
      return data
    }
  }

  func list(_ path: String) throws -> [BackendEntry] { [] }

  func stat(_ path: String) throws -> BackendStat {
    guard path == "/" else { throw BackendError.notFound }
    return BackendStat(kind: .directory)
  }

  // A replay sends a change again under the same ID, so its receipt answers it.
  func change(_ request: BackendRequest, operation: String) throws -> BackendReply {
    guard case .write(let path, let data) = request else { throw BackendError.denied }
    lock.withLock {
      if kept.insert("\(operation) \(path)").inserted { invoices[path] = data }
    }
    return .done
  }
}

let ledger = Ledger()
let runtime = try await Runtime.create(Create(tools: [javascript(), fs(backend: ledger)]))
_ = try runtime.js.spawn(
  "require('node:fs').writeFileSync('invoice', 'paid')", SpawnOptions(id: "turn-7"))
precondition(ledger.receipts == ["turn-7#1 /invoice"])
print("turn-7#1 /invoice")
