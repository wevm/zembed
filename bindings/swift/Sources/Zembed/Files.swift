import CZembed
import Foundation

/// A file's metadata, with Node's `Stats` names.
public struct Stat: Sendable, Equatable {
  public enum Kind: String, Sendable { case file, directory, symlink }
  public var type: Kind
  public var size: UInt64
  public var mode: UInt32
  public var uid: UInt32
  public var gid: UInt32
  public var nlink: UInt32
  public var atimeMs: Double
  public var mtimeMs: Double
  public var ctimeMs: Double
  public var birthtimeMs: Double

  init(_ json: Json) {
    type = Kind(rawValue: json["type"]?.string ?? "") ?? .file
    size = UInt64(json["size"]?.number ?? 0)
    mode = UInt32(json["mode"]?.number ?? 0)
    uid = UInt32(json["uid"]?.number ?? 0)
    gid = UInt32(json["gid"]?.number ?? 0)
    nlink = UInt32(json["nlink"]?.number ?? 0)
    atimeMs = json["atimeMs"]?.number ?? 0
    mtimeMs = json["mtimeMs"]?.number ?? 0
    ctimeMs = json["ctimeMs"]?.number ?? 0
    birthtimeMs = json["birthtimeMs"]?.number ?? 0
  }

  // `zembed_stat`: type 0 is a file, 1 a directory and 2 a symbolic link.
  init(_ raw: zembed_stat) {
    type = [Kind.file, .directory, .symlink][Int(min(raw.type, 2))]
    size = UInt64(raw.size)
    mode = raw.mode
    uid = raw.uid
    gid = raw.gid
    nlink = raw.nlink
    atimeMs = raw.atime_ms
    mtimeMs = raw.mtime_ms
    ctimeMs = raw.ctime_ms
    birthtimeMs = raw.birthtime_ms
  }
}

/// One private volume revision: the machine's 16-byte incarnation and a revision number.
public struct Version: Sendable, Hashable, Codable {
  public var incarnation: [UInt8]
  public var revision: UInt32

  public init(incarnation: [UInt8], revision: UInt32) {
    self.incarnation = incarnation
    self.revision = revision
  }

  // The core's token: 32 lowercase hex digits, a colon and the decimal revision.
  init(token: String) {
    let parts = token.split(separator: ":", maxSplits: 1)
    let hex = Array(parts.first ?? "")
    incarnation = (0..<16).map { i in
      guard i * 2 + 1 < hex.count else { return 0 }
      return UInt8(String(hex[i * 2...i * 2 + 1]), radix: 16) ?? 0
    }
    revision = parts.count == 2 ? UInt32(parts[1]) ?? 0 : 0
  }

  var token: String {
    incarnation.map { String(format: "%02x", $0) }.joined() + ":\(revision)"
  }
}

/// A file as `readText` observed it, never a grant. `edit` refuses a file that changed since.
/// Save it with its `Codable` form to retry an edit after a restart.
public struct Observation: Sendable, Equatable, Codable {
  /// Canonical absolute name.
  public var path: String
  /// The volume revision at read time.
  public var version: Version
  /// First observed byte.
  public var startByte: UInt32
  /// First excluded byte.
  public var endByte: UInt32
  /// Whether the window covers the whole file.
  public var whole: Bool

  public init(path: String, version: Version, startByte: UInt32, endByte: UInt32, whole: Bool) {
    self.path = path
    self.version = version
    self.startByte = startByte
    self.endByte = endByte
    self.whole = whole
  }

  init(_ json: Json) {
    path = json["path"]?.string ?? ""
    version = Version(token: json["version"]?.string ?? "")
    startByte = UInt32(json["startByte"]?.number ?? 0)
    endByte = UInt32(json["endByte"]?.number ?? 0)
    whole = json["whole"] == .bool(true)
  }

  var json: Json {
    [
      "path": .string(path), "version": .string(version.token), "startByte": .number(Double(startByte)),
      "endByte": .number(Double(endByte)), "whole": .bool(whole),
    ]
  }
}

/// A window of a file's lines.
public struct TextWindow: Sendable, Equatable {
  public var file: Observation
  public var text: String
  public var startLine: UInt32
  public var lineCount: UInt32
  public var truncated: Bool

  init(_ json: Json) {
    file = Observation(json["file"] ?? .null)
    text = json["text"]?.string ?? ""
    startLine = UInt32(json["startLine"]?.number ?? 1)
    lineCount = UInt32(json["lineCount"]?.number ?? 0)
    truncated = json["truncated"] == .bool(true)
  }
}

/// The outcome of a write. A mutation either publishes a new version or changes nothing.
public enum Commit: Sendable, Equatable, CustomStringConvertible {
  /// The change is published, with the changed paths and the version after it.
  case committed(paths: [String], version: Version)
  /// A stale observation or a name already in use.
  case conflict
  /// No exact match.
  case noMatch
  /// Several non-overlapping matches.
  case ambiguous

  init(_ json: Json) {
    switch json["status"]?.string {
    case "committed":
      self = .committed(
        paths: (json["paths"]?.array ?? []).compactMap(\.string),
        version: Version(token: json["version"]?.string ?? ""))
    case "no-match": self = .noMatch
    case "ambiguous": self = .ambiguous
    default: self = .conflict
    }
  }

  /// The core's status name, such as `committed` or `no-match`.
  public var description: String {
    switch self {
    case .committed: "committed"
    case .conflict: "conflict"
    case .noMatch: "no-match"
    case .ambiguous: "ambiguous"
    }
  }

  public var isCommitted: Bool {
    if case .committed = self { return true }
    return false
  }
}

/// One directory entry with its type.
public struct Dirent: Sendable, Equatable {
  public var name: String
  public var type: Stat.Kind

  public init(name: String, type: Stat.Kind) {
    self.name = name
    self.type = type
  }
}

/// Names a guarded edit in a stream, so a repeated request returns its first result.
public struct EditRequest: Sendable, Equatable {
  public var stream: String
  /// Starts at 1 and advances by one after each saved result.
  public var sequence: UInt32

  public init(stream: String, sequence: UInt32) {
    self.stream = stream
    self.sequence = sequence
  }
}

/// How `writeFile` treats an existing file.
public enum WriteMode: String, Sendable { case create, replace, upsert }

/// A view's private files, with Node's `fs` names. Each call checks the view's grants.
public struct Files: Sendable {
  let handle: Handle

  /// Runs one call in the guest's JSON form, such as `stat` with `{"path": "a"}`.
  @discardableResult
  public func call(_ action: String, _ input: Json) async throws -> Json {
    let bytes = try await handle.pended {
      try Core.with(action) { name in
        try Core.with(input.text) { text in try Core.buffer { zembed_runtime_fs(handle.raw, name, text, $0) } }
      }
    }
    return Json(parsing: Data(bytes)) ?? .null
  }

  // A binary read or listing copies into one host allocation, which the core sizes once
  // while it holds the runtime's lock.
  private func reserved(_ call: (UnsafePointer<zembed_reserve>, UnsafeMutablePointer<zembed_str>) -> Int32) throws -> [UInt8] {
    final class Lent { var bytes: UnsafeMutablePointer<UInt8>?; var count = 0 }
    let lent = Lent()
    defer { lent.bytes?.deallocate() }
    var reserve = zembed_reserve(
      context: Unmanaged.passUnretained(lent).toOpaque(),
      allocate: { context, len in
        let lent = Unmanaged<Lent>.fromOpaque(context!).takeUnretainedValue()
        lent.bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: max(Int(len), 1))
        lent.count = Int(len)
        return lent.bytes
      })
    var out = zembed_str()
    try Core.check(call(&reserve, &out))
    guard let bytes = lent.bytes else { return [] }
    return Array(UnsafeBufferPointer(start: bytes, count: lent.count))
  }

  // A write's bytes and its commit cross the core with no JSON.
  private func write(_ mode: UInt32, _ path: String, _ data: [UInt8]) async throws -> Commit {
    try await handle.pended {
      try Core.with(path) { name in
        try Core.with(data) { raw in
          var commit = zembed_commit()
          try Core.check(zembed_runtime_fs_write(handle.raw, mode, name, raw, &commit))
          if commit.status != 0 { return .conflict }
          let token = withUnsafeBytes(of: commit.incarnation) { $0.map { String(format: "%02x", $0) }.joined() }
          let written = withUnsafeBytes(of: commit.path) { String(decoding: $0.prefix(Int(commit.path_len)), as: UTF8.self) }
          return .committed(paths: [written], version: Version(token: "\(token):\(commit.revision)"))
        }
      }
    }
  }

  private func stat(_ path: String, follow: UInt32) async throws -> Stat {
    try await handle.pended {
      try Core.with(path) { name in
        var out = zembed_stat()
        try Core.check(zembed_runtime_fs_stat(handle.raw, name, follow, &out))
        return Stat(out)
      }
    }
  }

  /// Reads the whole file, or up to `length` bytes at `offset`.
  public func readFile(_ path: String, offset: UInt64? = nil, length: UInt32? = nil) async throws -> [UInt8] {
    try await handle.pended {
      try Core.with(path) { name in
        try reserved { reserve, out in
          zembed_runtime_fs_read(handle.raw, name, offset ?? 0, length ?? UInt32.max, reserve, out)
        }
      }
    }
  }

  /// Reads a whole file as UTF-8.
  public func readFile(_ path: String, encoding: String) async throws -> String {
    try await call("readFile", ["path": .string(path), "encoding": .string(encoding)]).string ?? ""
  }

  /// Reads a window of lines with the observation that `edit` and `writeText` check.
  public func readText(_ path: String, startLine: UInt32 = 1, lineCount: UInt32? = nil) async throws -> TextWindow {
    var input: JsonObject = ["path": .string(path), "startLine": .number(Double(startLine))]
    if let lineCount { input["lineCount"] = .number(Double(lineCount)) }
    return TextWindow(try await call("readText", .object(input)))
  }

  /// Replaces `oldText` in the observed file, unless it changed since the observation.
  /// With a store, `request` keeps a receipt, so a retry returns the first result.
  public func edit(
    _ file: Observation, oldText: String, newText: String, replaceAll: Bool = false,
    request: EditRequest? = nil
  ) async throws -> Commit {
    var input: JsonObject = [
      "file": file.json, "oldText": .string(oldText), "newText": .string(newText), "replaceAll": .bool(replaceAll),
    ]
    if let request {
      input["request"] = ["stream": .string(request.stream), "sequence": .number(Double(request.sequence))]
    }
    return Commit(try await call("edit", .object(input)))
  }

  /// Replaces the observed file's text, unless it changed since the observation.
  public func writeText(_ file: Observation, _ text: String) async throws -> Commit {
    Commit(try await call("writeText", ["file": file.json, "text": .string(text)]))
  }

  /// Writes a path's text without an observation.
  public func writeText(_ path: String, _ text: String) async throws -> Commit {
    Commit(try await call("writeText", ["path": .string(path), "text": .string(text)]))
  }

  /// Creates or replaces a file. `create` returns `conflict` for an existing file.
  @discardableResult
  public func writeFile(_ path: String, _ text: String, mode: WriteMode = .upsert) async throws -> Commit {
    try await writeFile(path, bytes: Array(text.utf8), mode: mode)
  }

  @discardableResult
  public func writeFile(_ path: String, bytes: [UInt8], mode: WriteMode = .upsert) async throws -> Commit {
    let modes: [WriteMode: UInt32] = [.upsert: 0, .create: 1, .replace: 2]
    return try await write(modes[mode]!, path, bytes)
  }

  /// Appends at the end of a file, creating a missing file under an existing directory.
  @discardableResult
  public func appendFile(_ path: String, _ text: String) async throws -> Commit {
    try await appendFile(path, bytes: Array(text.utf8))
  }

  @discardableResult
  public func appendFile(_ path: String, bytes: [UInt8]) async throws -> Commit {
    try await write(3, path, bytes)
  }

  public func stat(_ path: String) async throws -> Stat { try await stat(path, follow: 1) }
  public func lstat(_ path: String) async throws -> Stat { try await stat(path, follow: 0) }
  public func access(_ path: String) async throws { try await call("access", ["path": .string(path)]) }
  public func realpath(_ path: String) async throws -> String { try await call("realpath", ["path": .string(path)]).string ?? "" }
  public func mkdtemp(_ prefix: String) async throws -> String { try await call("mkdtemp", ["path": .string(prefix)]).string ?? "" }
  public func readlink(_ path: String) async throws -> String { try await call("readlink", ["path": .string(path)]).string ?? "" }

  public func readdir(_ path: String) async throws -> [String] {
    let names = try await handle.pended {
      try Core.with(path) { name in
        try reserved { reserve, out in zembed_runtime_fs_readdir(handle.raw, name, reserve, out) }
      }
    }
    return names.isEmpty ? [] : names.split(separator: 0, omittingEmptySubsequences: false).map {
      String(decoding: $0, as: UTF8.self)
    }
  }

  /// Lists a directory with each entry's type, as Node's `withFileTypes` does.
  public func readdirWithFileTypes(_ path: String) async throws -> [Dirent] {
    (try await call("readdir", ["path": .string(path), "withFileTypes": true]).array ?? []).map { entry in
      Dirent(name: entry["name"]?.string ?? "", type: Stat.Kind(rawValue: entry["type"]?.string ?? "") ?? .file)
    }
  }

  public func glob(_ pattern: String) async throws -> [String] {
    (try await call("glob", ["path": .string(pattern)]).array ?? []).compactMap(\.string)
  }

  public func mkdir(_ path: String, recursive: Bool = false) async throws {
    try await call("mkdir", ["path": .string(path), "recursive": .bool(recursive)])
  }

  public func rm(_ path: String, recursive: Bool = false, force: Bool = false) async throws {
    try await call("rm", ["path": .string(path), "recursive": .bool(recursive), "force": .bool(force)])
  }

  public func rmdir(_ path: String, recursive: Bool = false) async throws {
    try await call("rmdir", ["path": .string(path), "recursive": .bool(recursive)])
  }
  public func unlink(_ path: String) async throws { try await call("unlink", ["path": .string(path)]) }

  public func rename(_ from: String, to: String) async throws {
    try await call("rename", ["path": .string(from), "dest": .string(to)])
  }

  /// Copies one file. `exclusive` refuses to replace the destination.
  public func copyFile(_ path: String, to dest: String, exclusive: Bool = false) async throws {
    try await call("copyFile", ["path": .string(path), "dest": .string(dest), "exclusive": .bool(exclusive)])
  }

  /// Copies a file or, with `recursive`, a directory tree. `force` allows replacement.
  /// Copies `path` to `dest`. An option left nil takes the core's default, as Node's `cp`
  /// does: `recursive` false and `force` true.
  public func cp(_ path: String, to dest: String, recursive: Bool? = nil, force: Bool? = nil) async throws {
    var input: JsonObject = ["path": .string(path), "dest": .string(dest)]
    if let recursive { input["recursive"] = .bool(recursive) }
    if let force { input["force"] = .bool(force) }
    try await call("cp", .object(input))
  }

  public func truncate(_ path: String, length: UInt64 = 0) async throws {
    try await call("truncate", ["path": .string(path), "length": .number(Double(length))])
  }

  public func chmod(_ path: String, mode: UInt32) async throws {
    try await call("chmod", ["path": .string(path), "mode": .number(Double(mode))])
  }

  public func chown(_ path: String, uid: UInt32, gid: UInt32) async throws {
    try await call("chown", ["path": .string(path), "uid": .number(Double(uid)), "gid": .number(Double(gid))])
  }

  /// Sets access and modification times in seconds, as Node's numeric times count.
  public func utimes(_ path: String, atime: Double, mtime: Double) async throws {
    try await call("utimes", ["path": .string(path), "atime": .number(atime), "mtime": .number(mtime)])
  }

  /// Sets the times of a final symbolic link itself, as Node's `lutimes` does.
  public func lutimes(_ path: String, atime: Double, mtime: Double) async throws {
    try await call("lutimes", ["path": .string(path), "atime": .number(atime), "mtime": .number(mtime)])
  }

  public func symlink(_ target: String, path: String) async throws {
    try await call("symlink", ["target": .string(target), "path": .string(path)])
  }

  public func link(_ existing: String, path: String) async throws {
    try await call("link", ["path": .string(existing), "dest": .string(path)])
  }

  /// The edits to the read-only backend at `mount`, which the runtime keeps in its private
  /// tree. Throws `HostError.notFound` for a path that names no read-only mount, and
  /// `HostError.denied` without a read grant on it.
  public func changes(_ mount: String) async throws -> Changes {
    let reply = try await call("changes", ["path": .string(mount)])
    let names = { (key: String) in (reply[key]?.array ?? []).compactMap(\.string) }
    var files: [String: [UInt8]] = [:]
    for file in reply["files"]?.array ?? [] {
      guard let path = file["path"]?.string, let data = Data(base64Encoded: file["data"]?.string ?? "")
      else { throw HostError.storage }
      files[path] = Array(data)
    }
    let pairs = { (key: String, left: String, right: String) -> [String: String] in
      var out: [String: String] = [:]
      for item in reply[key]?.array ?? [] {
        if let a = item[left]?.string, let b = item[right]?.string { out[a] = b }
      }
      return out
    }
    var modes: [String: UInt32] = [:]
    for item in reply["modes"]?.array ?? [] {
      guard let path = item["path"]?.string, let mode = item["mode"]?.number.flatMap({ UInt32(exactly: $0) })
      else { continue }
      modes[path] = mode
    }
    return Changes(
      deleted: names("deleted"), directories: names("directories"), files: files,
      links: pairs("links", "path", "target"), modes: modes, moved: pairs("moved", "to", "from"),
      version: reply["version"]?.string)
  }

  /// Applies a Hand's `changes` to the read-only mount at `mount` against the `base` record it
  /// started from, all or none. A path the Hand left as `base` showed it keeps this runtime's
  /// newer edit. A path both sides changed differently, or a backend revision that differs from
  /// either record's, returns `.conflict` and changes nothing. A store commits every change at
  /// once. Throws `HostError.denied` without a write grant on the mount.
  public func apply(_ mount: String, _ changes: Changes, base: Changes) async throws -> Applied {
    let record = { (changes: Changes) -> Json in
      [
        "files": .array(
          changes.files.keys.sorted().map { path in
            ["path": .string(path), "data": .string(Base64.encode(changes.files[path] ?? []))]
          }),
        "directories": .array(changes.directories.map { .string($0) }),
        "deleted": .array(changes.deleted.map { .string($0) }),
        "links": .array(
          changes.links.keys.sorted().map { ["path": .string($0), "target": .string(changes.links[$0] ?? "")] }),
        "modes": .array(
          changes.modes.keys.sorted().map { ["path": .string($0), "mode": .number(Double(changes.modes[$0] ?? 0))] }),
        "moved": .array(
          changes.moved.keys.sorted().map { ["from": .string(changes.moved[$0] ?? ""), "to": .string($0)] }),
        "version": changes.version.map { .string($0) } ?? .null,
      ]
    }
    let reply = try await call(
      "apply", ["path": .string(mount), "changes": record(changes), "base": record(base)])
    let paths = (reply["paths"]?.array ?? []).compactMap(\.string)
    let version = reply["version"]?.string
    switch reply["status"]?.string {
    case "committed": return .committed(paths: paths, version: version)
    case "conflict": return .conflict(paths: paths, version: version)
    default: throw HostError.storage
    }
  }
}
