import CZembed
import Foundation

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
    }
  }
}

/// One directory entry of a backend. Order does not matter, since the volume sorts entries.
public struct BackendEntry: Sendable, Equatable {
  public enum Kind: Sendable { case file, directory }
  /// Name without a slash.
  public var name: String
  public var kind: Kind

  public init(name: String, kind: Kind) {
    self.name = name
    self.kind = kind
  }
}

/// What a path names and its size in bytes. Directories report zero.
public struct BackendStat: Sendable, Equatable {
  public var kind: BackendEntry.Kind
  public var size: UInt64

  public init(kind: BackendEntry.Kind, size: UInt64 = 0) {
    self.kind = kind
    self.size = size
  }
}

/// Host storage that replaces the private tree for `fs`, guest `tools.fs` and Node `fs`, or
/// serves one mount beside it. Paths are absolute below the root or the mount point, so
/// `/work/src/a` arrives as `/src/a` and the root as `/`. Calls are synchronous, since the core
/// calls them during its step.
///
/// A backend that leaves out `write`, `mkdir`, `remove` and `rename` and reports `isReadOnly`
/// stays read-only: the sandbox keeps every edit in its private tree, and `Files.changes`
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
  /// Whether the sandbox keeps the edits instead of calling the change methods.
  var isReadOnly: Bool { get }
  /// The revision the backend serves, such as a commit. `Files.changes` reports it.
  var version: String? { get }
}

extension Backend {
  public func write(_ path: String, _ data: [UInt8]) throws { throw BackendError.denied }
  public func mkdir(_ path: String) throws { throw BackendError.denied }
  public func remove(_ path: String) throws { throw BackendError.denied }
  public func rename(_ path: String, to target: String) throws { throw BackendError.denied }
  public var isReadOnly: Bool { false }
  public var version: String? { nil }
}

/// A read-only mount's edits, from `Files.changes` or for `Files.apply`. Paths are absolute
/// below the mount, and each list is sorted.
public struct Changes: Sendable, Equatable {
  /// Each path removed from the backend's view, with everything below it.
  public var deleted: [String]
  /// Each directory made that the backend lacks.
  public var directories: [String]
  /// Each file written, with its bytes.
  public var files: [String: [UInt8]]
  /// The backend's `version` when the edits were read.
  public var version: String?

  public init(
    deleted: [String] = [], directories: [String] = [], files: [String: [UInt8]] = [:],
    version: String? = nil
  ) {
    self.deleted = deleted
    self.directories = directories
    self.files = files
    self.version = version
  }
}

// Serves one backend call from the core. Bits 8 and up of `op` name the backend: `backend`, or
// a mount in order. A reply's bytes go into `sink`, which the core lends for this call alone.
func serve(
  _ backends: [any Backend], op: UInt32, path: String, arg: [UInt8],
  sink: OpaquePointer?
) -> UInt32 {
  let index = Int(op >> 8)
  guard index < backends.count else { return UInt32(ZEMBED_BACKEND_STORAGE) }
  let backend = backends[index]
  func written(_ data: [UInt8]) -> UInt32 {
    guard let length = UInt32(exactly: data.count) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
    if data.isEmpty { return UInt32(ZEMBED_BACKEND_OK) }
    guard let out = zembed_sink_reserve(sink, length) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
    data.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: data.count) }
    return UInt32(ZEMBED_BACKEND_OK)
  }
  do {
    switch op & 0xff {
    case UInt32(ZEMBED_BACKEND_OP_READ): return written(try backend.read(path))
    case UInt32(ZEMBED_BACKEND_OP_LIST):
      var out: [UInt8] = []
      for entry in try backend.list(path) {
        out.append(entry.kind == .directory ? 1 : 0)
        out += Array(entry.name.utf8)
        out.append(0)
      }
      return written(out)
    case UInt32(ZEMBED_BACKEND_OP_STAT):
      let stat = try backend.stat(path)
      var out: [UInt8] = [stat.kind == .directory ? 1 : 0]
      withUnsafeBytes(of: stat.size.littleEndian) { out += $0 }
      return written(out)
    case UInt32(ZEMBED_BACKEND_OP_WRITE): try backend.write(path, arg)
    case UInt32(ZEMBED_BACKEND_OP_MKDIR): try backend.mkdir(path)
    case UInt32(ZEMBED_BACKEND_OP_REMOVE): try backend.remove(path)
    case UInt32(ZEMBED_BACKEND_OP_RENAME):
      guard let target = String(bytes: arg, encoding: .utf8) else { return UInt32(ZEMBED_BACKEND_STORAGE) }
      try backend.rename(path, to: target)
    case UInt32(ZEMBED_BACKEND_OP_VERSION):
      guard let version = backend.version else { return UInt32(ZEMBED_BACKEND_NOT_FOUND) }
      return written(Array(version.utf8))
    default: return UInt32(ZEMBED_BACKEND_STORAGE)
    }
    return UInt32(ZEMBED_BACKEND_OK)
  } catch let error as BackendError {
    return error.code
  } catch {
    return UInt32(ZEMBED_BACKEND_STORAGE)
  }
}
