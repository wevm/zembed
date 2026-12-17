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
}

/// A file as `readText` observed it. `edit` refuses a file that changed since.
public struct Observation: Sendable, Equatable {
  let json: Json
  public var path: String { json["path"]?.string ?? "" }
}

/// A window of a file's lines.
public struct TextWindow: Sendable, Equatable {
  public var file: Observation
  public var text: String
  public var startLine: UInt32
  public var lineCount: UInt32
  public var truncated: Bool

  init(_ json: Json) {
    file = Observation(json: json["file"] ?? .null)
    text = json["text"]?.string ?? ""
    startLine = UInt32(json["startLine"]?.number ?? 1)
    lineCount = UInt32(json["lineCount"]?.number ?? 0)
    truncated = json["truncated"] == .bool(true)
  }
}

/// The outcome of a checked write.
public enum Commit: String, Sendable, Equatable {
  case committed, conflict
  case noMatch = "no-match"
  case ambiguous

  init(_ json: Json) { self = Commit(rawValue: json["status"]?.string ?? "") ?? .conflict }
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
  public func call(_ action: String, _ input: Json) throws -> Json {
    let bytes = try Core.with(action) { name in
      try Core.with(input.text) { text in try Core.buffer { zembed_sandbox_fs(handle.raw, name, text, $0) } }
    }
    return Json(parsing: Data(bytes)) ?? .null
  }

  /// File bytes cross the core raw: a write's payload beside its options, a read's reply as is.
  private func bytes(_ action: String, _ input: Json, _ data: [UInt8]) throws -> [UInt8] {
    try Core.with(action) { name in
      try Core.with(input.text) { text in
        try Core.with(data) { raw in
          try Core.buffer { zembed_sandbox_fs_bytes(handle.raw, name, text, raw, $0) }
        }
      }
    }
  }

  public func readFile(_ path: String) throws -> [UInt8] {
    try bytes("readFile", ["path": .string(path), "encoding": "buffer"], [])
  }

  /// Reads a whole file as UTF-8.
  public func readFile(_ path: String, encoding: String) throws -> String {
    try call("readFile", ["path": .string(path), "encoding": .string(encoding)]).string ?? ""
  }

  /// Reads a window of lines with the observation that `edit` and `writeText` check.
  public func readText(_ path: String, startLine: UInt32 = 1, lineCount: UInt32? = nil) throws -> TextWindow {
    var input: [String: Json] = ["path": .string(path), "startLine": .number(Double(startLine))]
    if let lineCount { input["lineCount"] = .number(Double(lineCount)) }
    return TextWindow(try call("readText", .object(input)))
  }

  /// Replaces `oldText` in the observed file, unless it changed since the observation.
  /// With a store, `request` keeps a receipt, so a retry returns the first result.
  public func edit(
    _ file: Observation, oldText: String, newText: String, replaceAll: Bool = false,
    request: EditRequest? = nil
  ) throws -> Commit {
    var input: [String: Json] = [
      "file": file.json, "oldText": .string(oldText), "newText": .string(newText), "replaceAll": .bool(replaceAll),
    ]
    if let request {
      input["request"] = ["stream": .string(request.stream), "sequence": .number(Double(request.sequence))]
    }
    return Commit(try call("edit", .object(input)))
  }

  /// Replaces the observed file's text, unless it changed since the observation.
  public func writeText(_ file: Observation, _ text: String) throws -> Commit {
    Commit(try call("writeText", ["file": file.json, "text": .string(text)]))
  }

  /// Writes a path's text without an observation.
  public func writeText(_ path: String, _ text: String) throws -> Commit {
    Commit(try call("writeText", ["path": .string(path), "text": .string(text)]))
  }

  public func writeFile(_ path: String, _ text: String, mode: WriteMode = .upsert) throws {
    try call("writeFile", ["path": .string(path), "data": .string(text), "mode": .string(mode.rawValue)])
  }

  public func writeFile(_ path: String, bytes: [UInt8], mode: WriteMode = .upsert) throws {
    _ = try self.bytes("writeFile", ["path": .string(path), "mode": .string(mode.rawValue)], bytes)
  }

  public func appendFile(_ path: String, _ text: String) throws {
    try call("appendFile", ["path": .string(path), "data": .string(text)])
  }

  public func appendFile(_ path: String, bytes: [UInt8]) throws {
    _ = try self.bytes("appendFile", ["path": .string(path)], bytes)
  }

  public func stat(_ path: String) throws -> Stat { Stat(try call("stat", ["path": .string(path)])) }
  public func lstat(_ path: String) throws -> Stat { Stat(try call("lstat", ["path": .string(path)])) }
  public func access(_ path: String) throws { try call("access", ["path": .string(path)]) }
  public func realpath(_ path: String) throws -> String { try call("realpath", ["path": .string(path)]).string ?? "" }
  public func mkdtemp(_ prefix: String) throws -> String { try call("mkdtemp", ["path": .string(prefix)]).string ?? "" }
  public func readlink(_ path: String) throws -> String { try call("readlink", ["path": .string(path)]).string ?? "" }

  public func readdir(_ path: String) throws -> [String] {
    (try call("readdir", ["path": .string(path)]).array ?? []).compactMap(\.string)
  }

  public func glob(_ pattern: String) throws -> [String] {
    (try call("glob", ["path": .string(pattern)]).array ?? []).compactMap(\.string)
  }

  public func mkdir(_ path: String, recursive: Bool = false) throws {
    try call("mkdir", ["path": .string(path), "recursive": .bool(recursive)])
  }

  public func rm(_ path: String, recursive: Bool = false, force: Bool = false) throws {
    try call("rm", ["path": .string(path), "recursive": .bool(recursive), "force": .bool(force)])
  }

  public func rmdir(_ path: String) throws { try call("rmdir", ["path": .string(path)]) }
  public func unlink(_ path: String) throws { try call("unlink", ["path": .string(path)]) }

  public func rename(_ from: String, to: String) throws {
    try call("rename", ["path": .string(from), "dest": .string(to)])
  }

  public func copyFile(_ path: String, to dest: String) throws {
    try call("copyFile", ["path": .string(path), "dest": .string(dest)])
  }

  public func truncate(_ path: String, length: UInt64 = 0) throws {
    try call("truncate", ["path": .string(path), "length": .number(Double(length))])
  }

  public func chmod(_ path: String, mode: UInt32) throws {
    try call("chmod", ["path": .string(path), "mode": .number(Double(mode))])
  }

  public func chown(_ path: String, uid: UInt32, gid: UInt32) throws {
    try call("chown", ["path": .string(path), "uid": .number(Double(uid)), "gid": .number(Double(gid))])
  }

  /// Sets access and modification times in seconds, as Node's numeric times count.
  public func utimes(_ path: String, atime: Double, mtime: Double) throws {
    try call("utimes", ["path": .string(path), "atime": .number(atime), "mtime": .number(mtime)])
  }

  /// Sets the times of a final symbolic link itself, as Node's `lutimes` does.
  public func lutimes(_ path: String, atime: Double, mtime: Double) throws {
    try call("lutimes", ["path": .string(path), "atime": .number(atime), "mtime": .number(mtime)])
  }

  public func symlink(_ target: String, path: String) throws {
    try call("symlink", ["target": .string(target), "path": .string(path)])
  }

  public func link(_ existing: String, path: String) throws {
    try call("link", ["path": .string(existing), "dest": .string(path)])
  }
}
