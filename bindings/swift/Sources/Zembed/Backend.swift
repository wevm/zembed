import CZembed
import Foundation
#if canImport(FoundationNetworking)
  import FoundationNetworking
#endif

/// A backend's refusal. The guest reads each case as its Node code, such as `ENOENT`. Any other
/// thrown error reports `storage`.
public enum BackendError: Error, Sendable, Equatable {
  /// The path or its parent does not exist.
  case notFound
  /// A file or directory already holds the path.
  case exists
  /// A parent is a file.
  case notDirectory
  /// The path names a directory where a file was required.
  case isDirectory
  /// Remove or rename met a directory that has entries.
  case notEmpty
  /// The storage refused the operation.
  case denied
  /// The storage failed.
  case storage
  /// The target lies on other storage.
  case crossDevice
  /// The path is in use and cannot move or go.
  case busy
  /// The storage cannot hold the name, such as one with a backslash.
  case invalidPath

  var code: UInt32 {
    switch self {
    case .notFound: UInt32(ZEMBED_BACKEND_NOT_FOUND)
    case .exists: UInt32(ZEMBED_BACKEND_EXISTS)
    case .notDirectory: UInt32(ZEMBED_BACKEND_NOT_DIRECTORY)
    case .isDirectory: UInt32(ZEMBED_BACKEND_IS_DIRECTORY)
    case .notEmpty: UInt32(ZEMBED_BACKEND_NOT_EMPTY)
    case .denied: UInt32(ZEMBED_BACKEND_DENIED)
    case .storage: UInt32(ZEMBED_BACKEND_STORAGE)
    case .crossDevice: UInt32(ZEMBED_BACKEND_CROSS_DEVICE)
    case .busy: UInt32(ZEMBED_BACKEND_BUSY)
    case .invalidPath: UInt32(ZEMBED_BACKEND_INVALID_PATH)
    }
  }
}

/// One directory entry of a backend. Order does not matter, since the volume sorts entries.
public struct BackendEntry: Sendable, Equatable {
  /// A `symlink`'s `read` returns its target.
  public enum Kind: Sendable { case file, directory, symlink }
  /// Name without a slash.
  public var name: String
  public var kind: Kind

  public init(name: String, kind: Kind) {
    self.name = name
    self.kind = kind
  }
}

/// What a path names and its size in bytes. Directories report zero, and a link counts its
/// target's bytes. A `nil` field reads as the default: permission bits `0o644` for a file,
/// `0o755` for a directory and `0o777` for a link, and the runtime clock.
public struct BackendStat: Sendable, Equatable {
  public var kind: BackendEntry.Kind
  public var size: UInt64
  /// The permission bits, such as `0o755`.
  public var mode: UInt32?
  /// The modification time.
  public var modified: Date?

  public init(kind: BackendEntry.Kind, size: UInt64 = 0, mode: UInt32? = nil, modified: Date? = nil) {
    self.kind = kind
    self.size = size
    self.mode = mode
    self.modified = modified
  }
}

/// Host storage that replaces the private tree for `fs`, guest `tools.fs` and Node `fs`, or
/// serves one mount beside it. Paths are absolute below the root or the mount point, so
/// `/work/src/a` arrives as `/src/a` and the root as `/`. Calls are synchronous, since the core
/// calls them during its step. Storage that needs a wait conforms to `AsyncBackend` instead.
///
/// A backend that leaves out `write`, `mkdir`, `remove` and `rename` and reports `isReadOnly`
/// stays read-only: the runtime keeps every edit in its private tree, and `Files.changes`
/// reads the edits back. A backend stores no metadata.
public protocol Backend: Sendable {
  /// Returns a file's bytes.
  func read(_ path: String) throws -> [UInt8]
  /// Lists a directory.
  func list(_ path: String) throws -> [BackendEntry]
  /// Describes a path, or throws `BackendError.notFound`.
  func stat(_ path: String) throws -> BackendStat
  /// Creates or replaces a file. The parent exists.
  func write(_ path: String, _ data: [UInt8]) throws
  /// Creates one directory. The parent exists.
  func mkdir(_ path: String) throws
  /// Removes a file or an empty directory.
  func remove(_ path: String) throws
  /// Moves a path, replacing a file or an empty directory at the target.
  func rename(_ path: String, to target: String) throws
  /// Answers one change, a `write`, `mkdir`, `remove` or `rename`, with the operation ID of the
  /// guest call that makes it: `turn-7/2` for a `tools.fs` call, or the cell's scope, `#` and
  /// the change's number for a Node file call, such as `turn-7#3`. A replay, a restore and a
  /// takeover send a change again under the same ID, and one call changes each path once, so a
  /// backend that keys a receipt on the ID and the path applies each change once. The ID is
  /// empty outside a journaled call, such as a host's own `Files` call. The default ignores it
  /// and calls the change method.
  func change(_ request: BackendRequest, operation: String) throws -> BackendReply
  /// Whether the runtime keeps the edits instead of calling the change methods.
  var isReadOnly: Bool { get }
  /// The revision the backend serves, such as a commit. `Files.changes` reports it.
  var version: String? { get }
  /// A GitHub repository the runtime serves itself, as `GitHub` reports. The runtime then
  /// sends the backend only `BackendRequest.fetch` and keeps the backend read-only.
  var repository: Repository? { get }
  /// A live mount, as `live` returns. The runtime then calls none of the methods above and
  /// reaches its worker only for a claim.
  var live: Live? { get }
}

extension Backend {
  public func write(_ path: String, _ data: [UInt8]) throws { throw BackendError.denied }
  public func mkdir(_ path: String) throws { throw BackendError.denied }
  public func remove(_ path: String) throws { throw BackendError.denied }
  public func rename(_ path: String, to target: String) throws { throw BackendError.denied }
  public func change(_ request: BackendRequest, operation: String) throws -> BackendReply {
    try answer(self, request)
  }
  public var isReadOnly: Bool { false }
  public var version: String? { nil }
  public var repository: Repository? { nil }
  public var live: Live? { nil }
}

/// A GitHub repository at one ref, which the runtime serves itself. An async create pins the
/// ref's commit and loads the file list, then each file loads on its first read from the
/// pinned commit and is checked against its blob SHA.
public struct Repository: Sendable, Equatable {
  /// The account or organization.
  public var owner: String
  /// The repository's name.
  public var repo: String
  /// A branch, tag or commit. `HEAD` names the default branch.
  public var ref: String
  /// A token sent as `Authorization: Bearer`.
  public var token: String?
  /// Globs relative to the repository root whose files load while the runtime prepares.
  public var preload: [String]
  /// The newest commits a read-only `.git` serves to `git`, at most 1000. Zero serves none.
  /// An async create lists them with one request per 100, and older trees and files load on
  /// first use. Preparing throws `storage` for a file list that GitHub truncates.
  public var history: UInt32

  public init(
    owner: String, repo: String, ref: String = "HEAD", token: String? = nil, preload: [String] = [],
    history: UInt32 = 0
  ) {
    self.owner = owner
    self.repo = repo
    self.ref = ref
    self.token = token
    self.preload = preload
    self.history = history
  }
}

/// A GitHub repository for `fs`, read-only. `fetch` sends each GET with its headers and returns
/// the status and body. It defaults to `URLSession.shared`.
public struct GitHub: AsyncBackend {
  public typealias Fetch = @Sendable (_ url: String, _ headers: [String: String]) async throws -> (UInt16, [UInt8])

  public let repository: Repository?
  private let fetch: Fetch

  public init(_ repository: Repository, fetch: Fetch? = nil) {
    self.repository = repository
    self.fetch = fetch ?? GitHub.session
  }

  public var isReadOnly: Bool { true }

  public func load(_ request: BackendRequest) async throws -> BackendReply {
    guard case .fetch(let url, let headers) = request else { throw BackendError.storage }
    let (status, body) = try await fetch(url, headers)
    return .response(status: status, body: body)
  }

  private static let session: Fetch = { url, headers in
    guard let address = URL(string: url) else { throw BackendError.storage }
    var request = URLRequest(url: address)
    for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    let (data, response) = try await URLSession.shared.data(for: request)
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    return (UInt16(clamping: status), Array(data))
  }
}

/// A read-only mount's edits, from `Files.changes` or for `Files.apply`. Paths are absolute
/// below the mount, and each list is sorted. Apply them in this order: the deletions outside
/// every move's target, then the moves, then the other deletions, then directories, modes,
/// files and links.
public struct Changes: Sendable, Equatable {
  /// Each path removed from the backend's view, with everything below it.
  public var deleted: [String]
  /// Each directory made that the backend lacks.
  public var directories: [String]
  /// Each file written, with its bytes.
  public var files: [String: [UInt8]]
  /// Each symbolic link made, with its target.
  public var links: [String: String]
  /// Each permission change: a written file's bits other than `0o644`, and a directory's that
  /// differ from the backend's, or from `0o755` for a directory made.
  public var modes: [String: UInt32]
  /// Each directory a rename moved, by its new path, with the backend's path it shows.
  public var moved: [String: String]
  /// The backend's `version` when the edits were read.
  public var version: String?

  public init(
    deleted: [String] = [], directories: [String] = [], files: [String: [UInt8]] = [:],
    links: [String: String] = [:], modes: [String: UInt32] = [:], moved: [String: String] = [:],
    version: String? = nil
  ) {
    self.deleted = deleted
    self.directories = directories
    self.files = files
    self.links = links
    self.modes = modes
    self.moved = moved
    self.version = version
  }
}

/// The outcome of `Files.apply`.
public enum Applied: Sendable, Equatable {
  /// Every change landed. Lists the paths that changed, sorted, and the backend's revision.
  case committed(paths: [String], version: String?)
  /// Nothing changed. Lists the paths both sides changed differently, sorted, and the backend's
  /// revision. A conflict over the revision lists none.
  case conflict(paths: [String], version: String?)
}

/// One request the runtime makes of a backend.
public enum BackendRequest: Sendable, Equatable {
  case read(String)
  case write(String, [UInt8])
  case list(String)
  case stat(String)
  case mkdir(String)
  case remove(String)
  case rename(String, to: String)
  case version
  /// One GET for a `Backend.repository`: the URL and its headers.
  case fetch(String, headers: [String: String])
}

/// A backend's answer to one `BackendRequest`, of the kind the request names.
public enum BackendReply: Sendable, Equatable {
  /// A file's bytes, for `read`.
  case data([UInt8])
  /// A directory's entries, for `list`.
  case entries([BackendEntry])
  /// A path's description, for `stat`.
  case stat(BackendStat)
  /// The revision, for `version`.
  case version(String?)
  /// A change took effect.
  case done
  /// The HTTP status and body, for `fetch`.
  case response(status: UInt16, body: [UInt8])
}

/// A backend whose storage needs a wait, such as a network call. The runtime awaits each
/// `load` and keeps its answer in the core, so each request reaches the backend once. A guest's
/// synchronous Node call on a request still waiting stops the cell at the call on an `fs.load`
/// wait, which `exec` and `next()` settle once the answer lands. A non-nil `version` answers at
/// once, which a checkpoint's binding needs.
public protocol AsyncBackend: Backend {
  /// Answers one request, or throws a `BackendError`.
  func load(_ request: BackendRequest) async throws -> BackendReply
  /// Answers one change with its operation ID, as `Backend.change` does. The default ignores
  /// the ID and calls `load`.
  func load(_ request: BackendRequest, operation: String) async throws -> BackendReply
}

extension AsyncBackend {
  public func read(_ path: String) throws -> [UInt8] { throw BackendError.storage }
  public func list(_ path: String) throws -> [BackendEntry] { throw BackendError.storage }
  public func stat(_ path: String) throws -> BackendStat { throw BackendError.storage }
  public func load(_ request: BackendRequest, operation: String) async throws -> BackendReply {
    try await load(request)
  }
}

// Serves one backend call from the core. Bits 8 and up of `op` name the backend: `backend`, or
// a mount in order. A reply's bytes go into `sink`, which the core lends for this call alone.
// An `AsyncBackend` answers `Pending`, and `loads` passes its answer to the core once it lands.
func serve(
  _ backends: [any Backend], loads: Loads, op: UInt32, path: String, arg: [UInt8],
  sink: OpaquePointer?
) -> UInt32 {
  let index = Int(op >> 8)
  guard index < backends.count else { return UInt32(ZEMBED_BACKEND_STORAGE) }
  let backend = backends[index]
  if let live = backend.live {
    loads.start(op: op, path: path, arg: arg) { await live.work(op & 0xff, path: path, arg: arg) }
    return UInt32(ZEMBED_BACKEND_PENDING)
  }
  // A change's path ends with a zero byte and the change's operation ID.
  let zero = path.firstIndex(of: "\0")
  let operation = zero.map { String(path[path.index(after: $0)...]) } ?? ""
  let name = zero.map { String(path[..<$0]) } ?? path
  let request: BackendRequest
  switch op & 0xff {
  case UInt32(ZEMBED_BACKEND_OP_READ): request = .read(name)
  case UInt32(ZEMBED_BACKEND_OP_WRITE): request = .write(name, arg)
  case UInt32(ZEMBED_BACKEND_OP_LIST): request = .list(name)
  case UInt32(ZEMBED_BACKEND_OP_STAT): request = .stat(name)
  case UInt32(ZEMBED_BACKEND_OP_MKDIR): request = .mkdir(name)
  case UInt32(ZEMBED_BACKEND_OP_REMOVE): request = .remove(name)
  case UInt32(ZEMBED_BACKEND_OP_RENAME):
    guard let target = String(bytes: arg, encoding: .utf8) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
    request = .rename(name, to: target)
  case UInt32(ZEMBED_BACKEND_OP_VERSION): request = .version
  // The argument holds one `Name: value` header per line.
  case UInt32(ZEMBED_BACKEND_OP_FETCH):
    guard let text = String(bytes: arg, encoding: .utf8) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
    var headers: [String: String] = [:]
    for line in text.split(separator: "\n") {
      guard let colon = line.firstIndex(of: ":") else { continue }
      headers[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
    }
    request = .fetch(path, headers: headers)
  default: return UInt32(ZEMBED_BACKEND_STORAGE)
  }
  // A declared revision answers at once, as Rust's default `call` answers it, so a checkpoint
  // can bind an asynchronous backend.
  if case .version = request, let version = backend.version, !version.isEmpty {
    let data = Array(version.utf8)
    guard let out = zembed_sink_reserve(sink, UInt32(data.count)) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
    data.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: data.count) }
    return UInt32(ZEMBED_BACKEND_OK)
  }
  let changes = zero != nil
  if let remote = backend as? any AsyncBackend {
    loads.start(op: op, path: path, arg: arg) {
      do {
        let reply = changes ? try await remote.load(request, operation: operation) : try await remote.load(request)
        return encode(op & 0xff, .success(reply))
      } catch {
        return encode(op & 0xff, .failure(error))
      }
    }
    return UInt32(ZEMBED_BACKEND_PENDING)
  }
  let (code, data) = encode(op & 0xff, Result {
    changes ? try backend.change(request, operation: operation) : try answer(backend, request)
  })
  if code == UInt32(ZEMBED_BACKEND_OK), !data.isEmpty {
    guard let out = zembed_sink_reserve(sink, UInt32(data.count)) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
    data.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: data.count) }
  }
  return code
}

// Answers a request through a synchronous backend's methods.
func answer(_ backend: any Backend, _ request: BackendRequest) throws -> BackendReply {
  switch request {
  case .read(let path): return .data(try backend.read(path))
  case .write(let path, let data): try backend.write(path, data)
  case .list(let path): return .entries(try backend.list(path))
  case .stat(let path): return .stat(try backend.stat(path))
  case .mkdir(let path): try backend.mkdir(path)
  case .remove(let path): try backend.remove(path)
  case .rename(let path, let target): try backend.rename(path, to: target)
  case .version: return .version(backend.version)
  case .fetch: throw BackendError.storage
  }
  return .done
}

// The kind byte of a list entry or a stat: 0 file, 1 directory, 2 symbolic link.
func kindByte(_ kind: BackendEntry.Kind) -> UInt8 {
  switch kind {
  case .file: 0
  case .directory: 1
  case .symlink: 2
  }
}

// A stat reply. The long form adds a flags byte (1 for the mode, 2 for the time), the
// permission bits and the modification time in nanoseconds since the Unix epoch.
func statBytes(_ stat: BackendStat) -> [UInt8] {
  var out: [UInt8] = [kindByte(stat.kind)]
  withUnsafeBytes(of: stat.size.littleEndian) { out += $0 }
  if stat.mode == nil && stat.modified == nil { return out }
  out.append((stat.mode == nil ? 0 : 1) | (stat.modified == nil ? 0 : 2))
  withUnsafeBytes(of: (stat.mode ?? 0).littleEndian) { out += $0 }
  let seconds = stat.modified?.timeIntervalSince1970 ?? 0
  let nanoseconds = Int64(exactly: (seconds * 1e9).rounded()) ?? 0
  withUnsafeBytes(of: nanoseconds.littleEndian) { out += $0 }
  assert(UInt64(out.count) == Bounds.backendStatBytes)
  return out
}

// The reply code and bytes the core reads for one answer to `op`. An answer of another kind
// than the request names, or a thrown error other than `BackendError`, reads as storage.
func encode(_ op: UInt32, _ result: Result<BackendReply, any Error>) -> (UInt32, [UInt8]) {
  let reply: BackendReply
  switch result {
  case .success(let value): reply = value
  case .failure(let error as BackendError): return (error.code, [])
  case .failure: return (UInt32(ZEMBED_BACKEND_STORAGE), [])
  }
  let ok = UInt32(ZEMBED_BACKEND_OK)
  switch (op, reply) {
  case (UInt32(ZEMBED_BACKEND_OP_READ), .data(let data)): return (ok, data)
  case (UInt32(ZEMBED_BACKEND_OP_LIST), .entries(let entries)):
    var out: [UInt8] = []
    for entry in entries {
      out.append(kindByte(entry.kind))
      out += Array(entry.name.utf8)
      out.append(0)
    }
    return (ok, out)
  case (UInt32(ZEMBED_BACKEND_OP_STAT), .stat(let stat)): return (ok, statBytes(stat))
  // A response is its status, two bytes little-endian, then its body.
  case (UInt32(ZEMBED_BACKEND_OP_FETCH), .response(let status, let body)):
    var out: [UInt8] = []
    withUnsafeBytes(of: status.littleEndian) { out += $0 }
    return (ok, out + body)
  case (UInt32(ZEMBED_BACKEND_OP_VERSION), .version(nil)): return (UInt32(ZEMBED_BACKEND_NOT_FOUND), [])
  case (UInt32(ZEMBED_BACKEND_OP_VERSION), .version(let version?)): return (ok, Array(version.utf8))
  case (UInt32(ZEMBED_BACKEND_OP_WRITE), .done), (UInt32(ZEMBED_BACKEND_OP_MKDIR), .done),
    (UInt32(ZEMBED_BACKEND_OP_REMOVE), .done), (UInt32(ZEMBED_BACKEND_OP_RENAME), .done):
    return (ok, [])
  default: return (UInt32(ZEMBED_BACKEND_STORAGE), [])
  }
}

/// The requests async backends still owe. Each answer goes to the core when it lands. An answer
/// that lands while the core still opens the runtime waits for `open`, and a closed runtime drops
/// it.
final class Loads: @unchecked Sendable {
  private struct Key: Hashable {
    var op: UInt32
    var path: String
    var arg: [UInt8]
  }

  private struct Landed {
    var key: Key
    var code: UInt32
    var data: [UInt8]
  }

  private let lock = NSLock()
  private var tasks: [Key: Task<Void, Never>] = [:]
  /// The owner handle once the runtime opens, and nil before and after.
  private var owner: OpaquePointer?
  /// Answers that landed during the open, which asks a repository for its tree.
  private var early: [Landed] = []
  private var closed = false

  func open(_ owner: OpaquePointer) {
    lock.withLock {
      self.owner = owner
      for landed in early { answer(owner, landed) }
      early = []
    }
  }

  func close() {
    lock.withLock {
      owner = nil
      closed = true
      early = []
    }
  }

  // Starts one load. A request the core asks again while its answer is owed stays one call.
  // The load returns the reply code and bytes the core reads.
  func start(op: UInt32, path: String, arg: [UInt8], _ load: @escaping @Sendable () async -> (UInt32, [UInt8])) {
    let key = Key(op: op, path: path, arg: arg)
    lock.lock()
    defer { lock.unlock() }
    guard tasks[key] == nil else { return }
    tasks[key] = Task {
      let (code, data) = await load()
      // The answer lands under the lock, so a waiter that sees no load left retries after
      // every answer reached the core or waits for `open`.
      lock.withLock {
        tasks[key] = nil
        let landed = Landed(key: key, code: code, data: data)
        if let owner {
          answer(owner, landed)
        } else if !closed {
          early.append(landed)
        }
      }
    }
  }

  // Passes one answer to the core. The caller holds the lock.
  private func answer(_ owner: OpaquePointer, _ landed: Landed) {
    let key = landed.key
    _ = Core.with(key.path) { name in
      Core.with(key.arg) { bytes in
        Core.with(landed.data) { reply in
          zembed_backend_answer(owner, key.op, name, bytes, landed.code, reply)
        }
      }
    }
  }

  /// Waits until every answer a backend owes has landed.
  func loaded() async {
    while true {
      let pending = lock.withLock { Array(tasks.values) }
      if pending.isEmpty { return }
      for task in pending { await task.value }
    }
  }
}
