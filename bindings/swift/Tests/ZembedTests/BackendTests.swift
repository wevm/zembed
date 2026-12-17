// Host storage through the Swift API: mounts beside the private tree, read-only backends whose
// edits the sandbox keeps, and a store that keeps those edits across restore.
import Foundation
import Testing
import Zembed

/// A flat map from backend path to bytes, where nil marks a directory.
final class Memory: Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var entries: [String: [UInt8]?] = [:]
  let isReadOnly: Bool
  let version: String?

  init(_ files: [String: String] = [:], readOnly: Bool = false, version: String? = nil) {
    for (path, text) in files {
      var parent = (path as NSString).deletingLastPathComponent
      while parent != "/" {
        entries[parent] = .some(nil)
        parent = (parent as NSString).deletingLastPathComponent
      }
      entries[path] = .some(Array(text.utf8))
    }
    isReadOnly = readOnly
    self.version = version
  }

  /// The bytes at `path` as text, or nil for a directory or a missing path.
  func text(_ path: String) -> String? {
    lock.withLock { entries[path].flatMap { $0 }.map { String(decoding: $0, as: UTF8.self) } }
  }

  var paths: [String] { lock.withLock { entries.keys.sorted() } }

  private static func parent(_ path: String) -> String {
    (path as NSString).deletingLastPathComponent
  }

  func read(_ path: String) throws -> [UInt8] {
    try lock.withLock {
      guard let entry = entries[path] else { throw BackendError.notFound }
      guard let data = entry else { throw BackendError.isDirectory }
      return data
    }
  }

  func list(_ path: String) throws -> [BackendEntry] {
    lock.withLock {
      entries.compactMap { key, value in
        guard Memory.parent(key) == path, key != "/" else { return nil }
        return BackendEntry(name: (key as NSString).lastPathComponent, kind: value == nil ? .directory : .file)
      }
    }
  }

  func stat(_ path: String) throws -> BackendStat {
    if path == "/" { return BackendStat(kind: .directory) }
    return try lock.withLock {
      guard let entry = entries[path] else { throw BackendError.notFound }
      guard let data = entry else { return BackendStat(kind: .directory) }
      return BackendStat(kind: .file, size: UInt64(data.count))
    }
  }

  func write(_ path: String, _ data: [UInt8]) throws {
    if isReadOnly { throw BackendError.denied }
    lock.withLock { entries[path] = .some(data) }
  }

  func mkdir(_ path: String) throws {
    if isReadOnly { throw BackendError.denied }
    try lock.withLock {
      if entries[path] != nil { throw BackendError.exists }
      entries[path] = .some(nil)
    }
  }

  func remove(_ path: String) throws {
    if isReadOnly { throw BackendError.denied }
    try lock.withLock {
      guard entries.removeValue(forKey: path) != nil else { throw BackendError.notFound }
    }
  }

  func rename(_ path: String, to target: String) throws {
    if isReadOnly { throw BackendError.denied }
    try lock.withLock {
      guard entries[path] != nil else { throw BackendError.notFound }
      for key in entries.keys where key == path || key.hasPrefix(path + "/") {
        entries[target + key.dropFirst(path.count)] = entries.removeValue(forKey: key)
      }
    }
  }
}

@Test func mountsRouteEachPathToItsLongestMatch() async throws {
  let app = Memory(["/a.ts": "A"])
  let docs = Memory()
  #expect(throws: HostError.unsupported) {
    try Sandbox.create(Create(store: try Store.memory(), tools: [fs(mounts: ["/repo": app])]))
  }
  let sandbox = try Sandbox.create(
    Create(tools: [javascript(), fs(mounts: ["/repos/app": app, "/repos/app/docs": docs])], cwd: "/repos/app"))
  #expect(try await sandbox.fs.readFile("a.ts", encoding: "utf8") == "A")
  try await sandbox.fs.writeFile("docs/guide.md", "D")
  #expect(docs.text("/guide.md") == "D")
  #expect(try await sandbox.fs.readdir("/repos/app") == ["a.ts", "docs"])
  #expect(try await sandbox.fs.readdir("/") == ["repos", "work"])
  // A rename across mounts fails before either side changes. A copy reads and writes.
  await #expect(throws: HostError.crossDevice) { try await sandbox.fs.rename("a.ts", to: "/work/a.ts") }
  try await sandbox.fs.copyFile("docs/guide.md", to: "/work/guide.md")
  #expect(try await sandbox.fs.readFile("/work/guide.md", encoding: "utf8") == "D")
  await #expect(throws: HostError.busy) { try await sandbox.fs.rm("docs", recursive: true) }
  // `/repos/app` never serves `/repos/application`, and no path falls through.
  await #expect(throws: HostError.denied) { try await sandbox.fs.writeFile("/repos/application", "x") }
  #expect(app.paths == ["/a.ts"])
  let run = try await sandbox.js.exec(
    """
    const codes = []
    for (const call of [() => tools.fs.rename('a.ts', '/work/a.ts'),
      () => tools.fs.rm('docs', { recursive: true })])
      try { await call() } catch (e) { codes.push(e.code) }
    text(codes.join())
    """)
  #expect(run.output == [.text("EXDEV,EBUSY")])
}

/// A backend that answers each request after a wait, and logs each request it receives.
final class Remote: AsyncBackend, @unchecked Sendable {
  let files: Memory
  private let lock = NSLock()
  private var log: [String] = []

  init(_ files: Memory) { self.files = files }

  var calls: [String] { lock.withLock { log } }
  func clear() { lock.withLock { log.removeAll() } }

  func load(_ request: BackendRequest) async throws -> BackendReply {
    let call: String
    switch request {
    case .read(let path): call = "read \(path)"
    case .write(let path, _): call = "write \(path)"
    case .list(let path): call = "list \(path)"
    case .stat(let path): call = "stat \(path)"
    case .mkdir(let path): call = "mkdir \(path)"
    case .remove(let path): call = "remove \(path)"
    case .rename(let path, _): call = "rename \(path)"
    case .version: call = "version"
    }
    lock.withLock { log.append(call) }
    try await Task.sleep(nanoseconds: 1_000_000)
    if request == .stat("/locked") { throw BackendError.busy }
    switch request {
    case .read(let path): return .data(try files.read(path))
    case .write(let path, let data): try files.write(path, data)
    case .list(let path): return .entries(try files.list(path))
    case .stat(let path): return .stat(try files.stat(path))
    case .mkdir(let path): try files.mkdir(path)
    case .remove(let path): try files.remove(path)
    case .rename(let path, let target): try files.rename(path, to: target)
    case .version: return .version(nil)
    }
    return .done
  }
}

@Test func asyncBackendsRunEachCallOnce() async throws {
  let remote = Remote(Memory(["/a.ts": "A", "/c.ts": "C", "/d.ts": "D"]))
  let node = Library.node.linked
  let sandbox = try Sandbox.create(
    Create(tools: [javascript(JavaScriptOptions(lib: node ? [.node] : [])), fs(mounts: ["/repo": remote])], cwd: "/repo"))
  #expect(try await sandbox.fs.readFile("a.ts", encoding: "utf8") == "A")
  remote.clear()
  try await sandbox.fs.writeFile("b.ts", "B")
  #expect(remote.calls.filter { $0 == "write /b.ts" }.count == 1)
  #expect(Set(remote.calls).count == remote.calls.count)
  #expect(remote.files.text("/b.ts") == "B")
  // A guest's async call waits for the answer.
  let read = try await sandbox.js.exec("text(await tools.fs.readFile('c.ts', 'utf8'))")
  #expect(read.output == [.text("C")])
  if node {
    // A loaded answer serves sync calls until the next change. A sync call on an unloaded
    // path fails before any effect.
    let run = try await sandbox.js.exec(
      """
      const node = require('node:fs')
      const out = [node.readFileSync('c.ts', 'utf8')]
      for (const call of [() => node.readFileSync('d.ts', 'utf8'), () => node.mkdirSync('e')])
        try { call() } catch (e) { out.push(e.code) }
      text(out.join())
      """)
    #expect(run.output == [.text("C,EAGAIN,EAGAIN")])
    #expect(!remote.files.paths.contains("/e"))
  }
  #expect(remote.calls.filter { $0 == "read /c.ts" }.count == 1)
  // A refusal that lands later reports its code, as one at once does.
  await #expect(throws: HostError.busy) { try await sandbox.fs.stat("locked") }
}

@Test func readOnlyMountsKeepEditsInThePrivateTree() async throws {
  let repo = Memory(["/a.ts": "A", "/old.ts": "O", "/docs/guide.md": "G"], readOnly: true, version: "c0ffee")
  let sandbox = try Sandbox.create(Create(tools: [fs(mounts: ["/repo": repo])], cwd: "/repo"))
  try await sandbox.fs.writeFile("a.ts", "B")
  try await sandbox.fs.rm("old.ts")
  try await sandbox.fs.mkdir("new")
  try await sandbox.fs.rename("docs/guide.md", to: "new/guide.md")
  // A directory the backend holds cannot move, as in Linux overlayfs.
  await #expect(throws: HostError.crossDevice) { try await sandbox.fs.rename("docs", to: "manual") }
  #expect(repo.text("/a.ts") == "A")
  #expect(repo.text("/docs/guide.md") == "G")
  #expect(try await sandbox.fs.readFile("a.ts", encoding: "utf8") == "B")
  #expect(try await sandbox.fs.readdir(".") == ["a.ts", "docs", "new"])
  await #expect(throws: HostError.notFound) { try await sandbox.fs.readFile("old.ts") }
  let changes = try await sandbox.fs.changes("/repo")
  #expect(
    changes
      == Changes(
        deleted: ["/docs/guide.md", "/old.ts"], directories: ["/new"],
        files: ["/a.ts": Array("B".utf8), "/new/guide.md": Array("G".utf8)], version: "c0ffee"))
  await #expect(throws: HostError.notFound) { try await sandbox.fs.changes("/work") }

  // Another sandbox over the same backend reaches the same view by applying the edits.
  let copy = try Sandbox.create(Create(tools: [fs(mounts: ["/repo": repo])]))
  try await copy.fs.apply("/repo", changes)
  #expect(try await copy.fs.readdir("/repo/docs") == [])
  #expect(try await copy.fs.readFile("/repo/new/guide.md", encoding: "utf8") == "G")
  let reader = try copy.scope(Scope(permissions: Permissions(read: ["/repo"], write: [])))
  await #expect(throws: HostError.denied) { try await reader.fs.apply("/repo", changes) }
  await #expect(throws: HostError.invalidPath) { try await copy.fs.apply("/repo", Changes(deleted: ["/"])) }
}

@Test func aStoreKeepsAReadOnlyMountsEdits() async throws {
  let repo = Memory(["/a.ts": "A", "/old.ts": "O"], readOnly: true)
  let store = try Store.memory()
  let options = Create(store: store, tools: [fs(mounts: ["/repo": repo])])
  do {
    let first = try Sandbox.create(options)
    try await first.fs.writeFile("/repo/a.ts", "kept")
    try await first.fs.rm("/repo/old.ts")
    first.close()
  }
  let next = try Sandbox.restore(options)
  #expect(try await next.fs.readFile("/repo/a.ts", encoding: "utf8") == "kept")
  await #expect(throws: HostError.notFound) { try await next.fs.access("/repo/old.ts") }
  #expect(repo.text("/a.ts") == "A")
}
