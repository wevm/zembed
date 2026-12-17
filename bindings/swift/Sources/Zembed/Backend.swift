import CZembed
import Foundation

/// A backend's refusal. Any other error a backend throws reports `storage`.
public enum BackendFailure: Error, Sendable, Equatable {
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

  var code: UInt32 {
    switch self {
    case .notFound: ZEMBED_BACKEND_NOT_FOUND
    case .exists: ZEMBED_BACKEND_EXISTS
    case .notDirectory: ZEMBED_BACKEND_NOT_DIRECTORY
    case .isDirectory: ZEMBED_BACKEND_IS_DIRECTORY
    case .notEmpty: ZEMBED_BACKEND_NOT_EMPTY
    case .denied: ZEMBED_BACKEND_DENIED
    case .storage: ZEMBED_BACKEND_STORAGE
    }
  }
}

/// What a backend path names.
public enum BackendKind: Sendable, Equatable { case file, directory }

/// One directory entry. Order does not matter, since the volume sorts entries.
public struct BackendEntry: Sendable, Equatable {
  /// Name without a slash.
  public var name: String
  public var kind: BackendKind

  public init(name: String, kind: BackendKind) {
    self.name = name
    self.kind = kind
  }
}

/// What a path names and its size in bytes. Directories report zero.
public struct BackendStat: Sendable, Equatable {
  public var kind: BackendKind
  public var size: UInt64

  public init(kind: BackendKind, size: UInt64 = 0) {
    self.kind = kind
    self.size = size
  }
}

/// Host storage that replaces the private tree for `fs`, guest `tools.fs` and Node `fs`. Paths
/// are absolute and relative to the root (`/work` by default), so `/work/src/a` arrives as
/// `/src/a` and the root as `/`. Every call is synchronous. Throw `BackendFailure` to refuse.
/// A backend excludes a store, so edits keep no receipts.
public protocol Backend: Sendable {
  /// Returns a file's bytes.
  func read(_ path: String) throws -> [UInt8]
  /// Creates or replaces a file. The parent exists.
  func write(_ path: String, _ data: [UInt8]) throws
  /// Lists a directory.
  func list(_ path: String) throws -> [BackendEntry]
  /// Describes a path, or throws `BackendFailure.notFound`.
  func stat(_ path: String) throws -> BackendStat
  /// Creates one directory. The parent exists.
  func mkdir(_ path: String) throws
  /// Removes a file or an empty directory.
  func remove(_ path: String) throws
  /// Moves a path, replacing a file or an empty directory at the target.
  func rename(_ path: String, to target: String) throws
}

// Serves one core call on `backend`. Replies with bytes go to `sink`, which the core lends.
func serve(
  _ backend: any Backend, _ op: UInt32, _ path: String, _ arg: [UInt8], _ sink: OpaquePointer?
) -> UInt32 {
  func fill(_ data: [UInt8]) -> UInt32 {
    guard let count = UInt32(exactly: data.count), let out = zembed_sink_reserve(sink, count)
    else { return ZEMBED_BACKEND_STORAGE }
    data.withUnsafeBufferPointer { out.update(from: $0.baseAddress!, count: data.count) }
    return ZEMBED_BACKEND_OK
  }
  do {
    switch op {
    case ZEMBED_BACKEND_OP_READ: return fill(try backend.read(path))
    case ZEMBED_BACKEND_OP_WRITE: try backend.write(path, arg)
    case ZEMBED_BACKEND_OP_LIST:
      var out: [UInt8] = []
      for entry in try backend.list(path) {
        out.append(entry.kind == .directory ? 1 : 0)
        out += Array(entry.name.utf8)
        out.append(0)
      }
      return fill(out)
    case ZEMBED_BACKEND_OP_STAT:
      let stat = try backend.stat(path)
      var size = stat.size.littleEndian
      return fill([stat.kind == .directory ? 1 : 0] + withUnsafeBytes(of: &size) { Array($0) })
    case ZEMBED_BACKEND_OP_MKDIR: try backend.mkdir(path)
    case ZEMBED_BACKEND_OP_REMOVE: try backend.remove(path)
    case ZEMBED_BACKEND_OP_RENAME:
      guard let target = String(bytes: arg, encoding: .utf8) else { return ZEMBED_BACKEND_STORAGE }
      try backend.rename(path, to: target)
    default: return ZEMBED_BACKEND_STORAGE
    }
    return ZEMBED_BACKEND_OK
  } catch let failure as BackendFailure {
    return failure.code
  } catch {
    return ZEMBED_BACKEND_STORAGE
  }
}
