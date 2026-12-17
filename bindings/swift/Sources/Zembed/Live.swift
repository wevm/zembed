import CZembed
import Foundation

/// A workspace's authenticated identity. A new revision alone never changes it.
public struct LiveBinding: Sendable, Hashable {
  public var tenant: String
  public var provider: String
  public var workspace: String
  public var incarnation: String

  public init(tenant: String, provider: String, workspace: String, incarnation: String) {
    self.tenant = tenant
    self.provider = provider
    self.workspace = workspace
    self.incarnation = incarnation
  }

  // A binding crosses as its four parts in order, each ending in a zero byte.
  var bytes: [UInt8] { [tenant, provider, workspace, incarnation].flatMap { Array($0.utf8) + [0] } }

  init?(bytes: ArraySlice<UInt8>) {
    let parts = bytes.split(separator: 0, omittingEmptySubsequences: false).dropLast()
    guard bytes.last == 0, parts.count == 4 else { return nil }
    let text = parts.map { String(decoding: $0, as: UTF8.self) }
    self.init(tenant: text[0], provider: text[1], workspace: text[2], incarnation: text[3])
  }
}

/// The authority a claim asks for: the view's rights on the mount point and the byte cap.
public struct LiveGrants: Sendable, Equatable {
  public var read: Bool
  public var write: Bool
  public var maxBytes: UInt32

  public init(read: Bool, write: Bool, maxBytes: UInt32) {
    self.read = read
    self.write = write
    self.maxBytes = maxBytes
  }
}

/// What an effect does to one file. All three reply with the file after the effect.
public enum LiveOp: UInt32, Sendable {
  case read = 0
  case append = 1
  case replace = 2
}

/// One effect. Reuse an ID only for the exact same request on the original binding.
public struct LiveRequest: Sendable, Equatable {
  /// Stable across process restarts.
  public var id: String
  /// Absolute and below the mount point. The worker receives it below the mount point.
  public var path: String
  public var op: LiveOp
  /// The bytes to append or to replace with. Empty for a read.
  public var bytes: [UInt8]
  /// The positive revision a replacement expects. Reads and appends take none.
  public var expectedRevision: UInt32?

  public init(id: String, path: String, op: LiveOp, bytes: [UInt8] = [], expectedRevision: UInt32? = nil) {
    self.id = id
    self.path = path
    self.op = op
    self.bytes = bytes
    self.expectedRevision = expectedRevision
  }
}

/// The file after the effect, at the effect's original position.
public struct LiveReply: Sendable, Equatable {
  public var bytes: [UInt8]
  public var revision: UInt32

  public init(bytes: [UInt8], revision: UInt32) {
    self.bytes = bytes
    self.revision = revision
  }
}

/// One observation of a worker's journal and file, which `Live.decide` turns into an action.
public struct LiveObservation: Sendable, Equatable {
  /// Whether the transaction's binding matches.
  public var binding: Bool
  /// Whether the request's epoch is the current one.
  public var epoch: Bool
  /// Whether the request matches the journal entry in full.
  public var exact: Bool
  /// The journal entry under the request's ID.
  public var record: LiveRecord
  /// Whether the expected or observed revision is current.
  public var revision: Bool
  /// Whether the request appends.
  public var append: Bool

  public init(binding: Bool, epoch: Bool, exact: Bool, record: LiveRecord, revision: Bool, append: Bool) {
    self.binding = binding
    self.epoch = epoch
    self.exact = exact
    self.record = record
    self.revision = revision
    self.append = append
  }
}

/// A worker's refusal, which the caller receives as the matching `HostError`. Any other thrown
/// error reads as `unavailable`.
public enum LiveError: Error, Sendable, Equatable {
  /// The binding or grants do not allow the request.
  case denied
  /// The file does not exist.
  case notFound
  /// The ID names another request, or a replacement's revision is stale.
  case conflict
  /// A newer claim fenced the epoch.
  case fenced
  /// An intent has no saved result.
  case uncertain
  /// A size passes the worker's bound.
  case limit
  /// The worker cannot answer now.
  case unavailable
  /// The request is malformed.
  case invalid
  /// The worker lacks the operation.
  case unsupported

  var code: UInt32 {
    switch self {
    case .denied: UInt32(ZEMBED_BACKEND_DENIED)
    case .notFound: UInt32(ZEMBED_BACKEND_NOT_FOUND)
    case .conflict: UInt32(ZEMBED_BACKEND_CONFLICT)
    case .fenced: UInt32(ZEMBED_BACKEND_FENCED)
    case .uncertain: UInt32(ZEMBED_BACKEND_UNCERTAIN)
    case .limit: UInt32(ZEMBED_BACKEND_LIMIT)
    case .unavailable: UInt32(ZEMBED_BACKEND_UNAVAILABLE)
    case .invalid: UInt32(ZEMBED_BACKEND_INVALID)
    case .unsupported: UInt32(ZEMBED_BACKEND_UNSUPPORTED)
    }
  }
}

/// The host's adapter to a live mount's authoritative journal. Throw a `LiveError`, such as
/// `.fenced` or `.conflict`, and the caller receives the matching `HostError`.
public protocol LiveWorker: Sendable {
  /// The identity on the current connection. The default throws `LiveError.unsupported`, and
  /// the core then skips the identity check.
  func binding() async throws -> LiveBinding
  /// Verifies the binding and grants, fences every older epoch and returns a positive epoch.
  /// The default throws `LiveError.unsupported`, and the core then issues epochs and fences
  /// older sessions of this sandbox itself. `expected` is nil for a mount without a binding.
  func claim(_ expected: LiveBinding?, grants: LiveGrants) async throws -> UInt32
  /// Checks the epoch, binding and grants within the effect's transaction.
  func execute(epoch: UInt32, _ request: LiveRequest) async throws -> LiveReply
}

extension LiveWorker {
  public func binding() async throws -> LiveBinding { throw LiveError.unsupported }
  public func claim(_ expected: LiveBinding?, grants: LiveGrants) async throws -> UInt32 {
    throw LiveError.unsupported
  }
}

/// A live mount for `fs`. Guest calls never reach it, and only `Files.claim` reaches its
/// worker. Each request body and reply holds at most `maxBytes`, positive and at most 16 MiB.
public struct Live: Backend {
  /// The identity the worker must report, compared before and after every call. Without it,
  /// the core skips the identity check.
  public let binding: LiveBinding?
  public let maxBytes: UInt32
  let worker: any LiveWorker

  public init(binding: LiveBinding? = nil, maxBytes: UInt32, worker: some LiveWorker) {
    self.binding = binding
    self.maxBytes = maxBytes
    self.worker = worker
  }

  public var live: Live? { self }
  public func read(_ path: String) throws -> [UInt8] { throw BackendError.denied }
  public func list(_ path: String) throws -> [BackendEntry] { throw BackendError.denied }
  public func stat(_ path: String) throws -> BackendStat { throw BackendError.denied }

  // The reply code and bytes of the worker's answer to one call the core sent. An epoch and a
  // revision cross as little-endian u32s, and a reply's bytes follow its revision.
  func work(_ op: UInt32, path: String, arg: [UInt8]) async -> (UInt32, [UInt8]) {
    do {
      switch op {
      case UInt32(ZEMBED_BACKEND_OP_BINDING):
        return (UInt32(ZEMBED_BACKEND_OK), try await worker.binding().bytes)
      // A claim's argument: read and write as one byte each, the cap as a u32, then the binding.
      case UInt32(ZEMBED_BACKEND_OP_CLAIM):
        // A claim without binding parts belongs to a mount without a binding.
        guard arg.count >= 6 else { throw LiveError.invalid }
        let expected = arg.count == 6 ? nil : LiveBinding(bytes: arg[6...])
        guard arg.count == 6 || expected != nil else { throw LiveError.invalid }
        let grants = LiveGrants(read: arg[0] != 0, write: arg[1] != 0, maxBytes: word(arg, 2))
        let epoch = try await worker.claim(expected, grants: grants)
        return (UInt32(ZEMBED_BACKEND_OK), withUnsafeBytes(of: epoch.littleEndian) { Array($0) })
      // An effect's argument: the epoch, op, expected revision and ID length as u32s, the ID,
      // then the bytes.
      case UInt32(ZEMBED_BACKEND_OP_EXECUTE):
        guard arg.count >= 16, case let size = Int(word(arg, 12)), arg.count >= 16 + size,
          let kind = LiveOp(rawValue: word(arg, 4))
        else { throw LiveError.invalid }
        let revision = word(arg, 8)
        let request = LiveRequest(
          id: String(decoding: arg[16..<16 + size], as: UTF8.self), path: path, op: kind,
          bytes: Array(arg[(16 + size)...]), expectedRevision: revision == 0 ? nil : revision)
        let reply = try await worker.execute(epoch: word(arg, 0), request)
        return (UInt32(ZEMBED_BACKEND_OK), withUnsafeBytes(of: reply.revision.littleEndian) { Array($0) } + reply.bytes)
      default: throw LiveError.denied
      }
    } catch let error as LiveError {
      return (error.code, [])
    } catch {
      return (UInt32(ZEMBED_BACKEND_UNAVAILABLE), [])
    }
  }

  /// The decision a worker applies within its transaction, as the sandbox core computes it.
  public static func decide(_ observation: LiveObservation) -> LiveAction {
    let flags =
      (observation.binding ? 1 : 0) | (observation.epoch ? 2 : 0) | (observation.exact ? 4 : 0)
      | (observation.revision ? 8 : 0) | (observation.append ? 16 : 0)
    return LiveAction(rawValue: zembed_live_decide(UInt32(flags), observation.record.rawValue)) ?? .commit
  }
}

/// A live mount over `worker`, as the other SDKs' `live` builds it. With `binding`, the worker
/// must report that identity.
public func live(binding: LiveBinding? = nil, maxBytes: UInt32, worker: some LiveWorker) -> Live {
  Live(binding: binding, maxBytes: maxBytes, worker: worker)
}

/// One claim of a live mount. A later claim fences it, and closing its view ends it. The claim
/// releases when the last reference goes.
public final class LiveSession: @unchecked Sendable {
  let raw: OpaquePointer
  let handle: Handle

  init(raw: OpaquePointer, handle: Handle) {
    self.raw = raw
    self.handle = handle
  }

  deinit { zembed_live_release(raw) }

  /// Runs one effect, or returns the saved reply of an effect the worker already ran.
  public func execute(_ request: LiveRequest) async throws -> LiveReply {
    guard let reply = try await bulk([request]).first else { throw HostError.invalid }
    return reply
  }

  /// Runs each effect in order and stops at the first failure. After an interruption, run the
  /// same list with the same IDs: the saved prefix replays.
  public func bulk(_ requests: [LiveRequest]) async throws -> [LiveReply] {
    // Each request is five little-endian u32s, then its ID, path and bytes.
    var data: [UInt8] = []
    for request in requests {
      let id = Array(request.id.utf8)
      let path = Array(request.path.utf8)
      let words = [
        request.op.rawValue, request.expectedRevision ?? 0, UInt32(id.count), UInt32(path.count),
        UInt32(request.bytes.count),
      ]
      for word in words { withUnsafeBytes(of: word.littleEndian) { data += $0 } }
      data += id + path + request.bytes
    }
    let out = try await handle.pended {
      try Core.with(data) { bytes in try Core.buffer { zembed_live_execute(raw, bytes, $0) } }
    }
    // Each reply is its revision and its length as little-endian u32s, then its bytes.
    var replies: [LiveReply] = []
    var at = 0
    while at + 8 <= out.count {
      let revision = word(out, at)
      let end = at + 8 + Int(word(out, at + 4))
      guard end <= out.count else { throw HostError.invalid }
      replies.append(LiveReply(bytes: Array(out[at + 8..<end]), revision: revision))
      at = end
    }
    return replies
  }
}

func word(_ bytes: [UInt8], _ at: Int) -> UInt32 {
  (0..<4).reduce(0) { value, i in value | UInt32(bytes[at + i]) << (8 * i) }
}

extension Files {
  /// Claims the live mount at `mount` for this view, which fences every earlier claim. Throws
  /// `HostError.notFound` for a path that names no live mount, `HostError.denied` when the view
  /// cannot read it, and the worker's refusal.
  public func claim(_ mount: String) async throws -> LiveSession {
    let raw: OpaquePointer = try await handle.pended {
      var out: OpaquePointer?
      try Core.check(Core.with(mount) { zembed_live_claim(handle.raw, $0, &out) })
      guard let out else { throw HostError.invalid }
      return out
    }
    return LiveSession(raw: raw, handle: handle)
  }
}
