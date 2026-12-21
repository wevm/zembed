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
  await #expect(throws: HostError.unsupported) {
    try await Sandbox.create(Create(store: try Store.memory(), tools: [fs(mounts: ["/repo": app])]))
  }
  let sandbox = try await Sandbox.create(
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

/// Memory that records each change's operation ID before the change lands.
final class Noted: Backend, @unchecked Sendable {
  let memory = Memory()
  private let lock = NSLock()
  private var noted: [String] = []
  var seen: [String] { lock.withLock { noted } }

  func read(_ path: String) throws -> [UInt8] { try memory.read(path) }
  func list(_ path: String) throws -> [BackendEntry] { try memory.list(path) }
  func stat(_ path: String) throws -> BackendStat { try memory.stat(path) }

  func change(_ request: BackendRequest, operation: String) throws -> BackendReply {
    guard case .write(let path, let data) = request else { throw BackendError.denied }
    lock.withLock { noted.append("\(operation) write \(path)") }
    try memory.write(path, data)
    return .done
  }
}

@Test func eachChangeCarriesItsCallsOperationID() async throws {
  let noted = Noted()
  let sandbox = try await Sandbox.create(Create(tools: [javascript(), fs(backend: noted)]))
  // A guest's `tools.fs` call takes its call's ID, and a host's own call carries none.
  let cell = try sandbox.js.spawn("await tools.fs.writeFile({ path: 'b', data: '2' })", SpawnOptions(id: "turn-s"))
  #expect(try await cell.next() == nil)
  _ = try await sandbox.fs.writeFile("e", "5")
  #expect(noted.seen == ["turn-s/1 write /b", " write /e"])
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
    case .fetch(let url, _): call = "fetch \(url)"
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
    case .fetch: throw BackendError.storage
    }
    return .done
  }
}

@Test func asyncBackendsRunEachCallOnce() async throws {
  let remote = Remote(Memory(["/a.ts": "A", "/c.ts": "C", "/d.ts": "D"]))
  let node = Library.node.linked
  let sandbox = try await Sandbox.create(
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
    // path waits inside the call, and its effect lands once.
    let run = try await sandbox.js.exec(
      """
      const node = require('node:fs')
      const out = [node.readFileSync('c.ts', 'utf8'), node.readFileSync('d.ts', 'utf8')]
      node.mkdirSync('e')
      out.push(node.statSync('e').isDirectory())
      text(out.join())
      """)
    #expect(run.output == [.text("C,D,true")])
    #expect(remote.calls.filter { $0 == "mkdir /e" }.count == 1)
  }
  #expect(remote.calls.filter { $0 == "read /c.ts" }.count == 1)
  // A refusal that lands later reports its code, as one at once does.
  await #expect(throws: HostError.busy) { try await sandbox.fs.stat("locked") }
}

@Test func readOnlyMountsKeepEditsInThePrivateTree() async throws {
  let repo = Memory(["/a.ts": "A", "/old.ts": "O", "/docs/guide.md": "G"], readOnly: true, version: "c0ffee")
  let sandbox = try await Sandbox.create(Create(tools: [fs(mounts: ["/repo": repo])], cwd: "/repo"))
  try await sandbox.fs.writeFile("a.ts", "B")
  try await sandbox.fs.rm("old.ts")
  try await sandbox.fs.mkdir("new")
  try await sandbox.fs.rename("docs/guide.md", to: "new/guide.md")
  // A directory the backend holds moves by redirect, so none of its files load.
  try await sandbox.fs.rename("docs", to: "manual")
  #expect(repo.text("/a.ts") == "A")
  #expect(repo.text("/docs/guide.md") == "G")
  #expect(try await sandbox.fs.readFile("a.ts", encoding: "utf8") == "B")
  #expect(try await sandbox.fs.readdir(".") == ["a.ts", "manual", "new"])
  await #expect(throws: HostError.notFound) { try await sandbox.fs.readFile("old.ts") }
  let changes = try await sandbox.fs.changes("/repo")
  #expect(
    changes
      == Changes(
        deleted: ["/docs", "/manual/guide.md", "/old.ts"], directories: ["/new"],
        files: ["/a.ts": Array("B".utf8), "/new/guide.md": Array("G".utf8)], moved: ["/manual": "/docs"],
        version: "c0ffee"))
  await #expect(throws: HostError.notFound) { try await sandbox.fs.changes("/work") }

  // Another sandbox over the same backend reaches the same view by applying the edits.
  let copy = try await Sandbox.create(Create(tools: [fs(mounts: ["/repo": repo])]))
  let base = try await copy.fs.changes("/repo")
  #expect(
    try await copy.fs.apply("/repo", changes, base: base)
      == .committed(
        paths: ["/a.ts", "/docs", "/manual", "/manual/guide.md", "/new", "/new/guide.md", "/old.ts"],
        version: "c0ffee"))
  #expect(try await copy.fs.readdir("/repo/manual") == [])
  #expect(try await copy.fs.readFile("/repo/new/guide.md", encoding: "utf8") == "G")
  // A Hand that changed a file this sandbox changed since the base gets a conflict.
  try await copy.fs.writeFile("/repo/a.ts", "C")
  var hand = changes
  hand.files["/a.ts"] = Array("D".utf8)
  hand.files["/b.ts"] = Array("E".utf8)
  #expect(try await copy.fs.apply("/repo", hand, base: changes) == .conflict(paths: ["/a.ts"], version: "c0ffee"))
  #expect(try await copy.fs.readFile("/repo/a.ts", encoding: "utf8") == "C")
  await #expect(throws: HostError.notFound) { try await copy.fs.readFile("/repo/b.ts") }
  let reader = try copy.scope(Scope(permissions: Permissions(read: ["/repo"], write: [])))
  await #expect(throws: HostError.denied) { try await reader.fs.apply("/repo", changes, base: base) }
  await #expect(throws: HostError.invalidPath) { try await copy.fs.apply("/repo", Changes(deleted: ["/"]), base: base) }
}

@Test func aStoreKeepsAReadOnlyMountsEdits() async throws {
  let repo = Memory(["/a.ts": "A", "/old.ts": "O"], readOnly: true)
  let store = try Store.memory()
  let options = Create(store: store, tools: [fs(mounts: ["/repo": repo])])
  do {
    let first = try await Sandbox.create(options)
    try await first.fs.writeFile("/repo/a.ts", "kept")
    try await first.fs.rm("/repo/old.ts")
    first.close()
  }
  let next = try await Sandbox.restore(options)
  #expect(try await next.fs.readFile("/repo/a.ts", encoding: "utf8") == "kept")
  await #expect(throws: HostError.notFound) { try await next.fs.access("/repo/old.ts") }
  #expect(repo.text("/a.ts") == "A")
}

/// Replies written by hand from GitHub's REST and raw APIs, and every request with its
/// authorization. Each blob SHA is `printf <bytes> | git hash-object --stdin`.
final class RecordedGitHub: @unchecked Sendable {
  static let commit = "0123456789abcdef0123456789abcdef01234567"
  static let api = "https://api.github.com/repos/wevm/demo"
  static let raw = "https://raw.githubusercontent.com/wevm/demo/\(commit)"
  private let lock = NSLock()
  private var log: [(url: String, auth: String?)] = []
  private let replies: [String: [UInt8]] = {
    let tree = """
      {"sha":"\(String(repeating: "2", count: 40))","truncated":false,"tree":[\
      {"mode":"100644","path":"README.md","sha":"45b983be36b73c0788dc9cbcb76cbb80fc7bb057","size":3,"type":"blob"},\
      {"mode":"040000","path":"src","sha":"\(String(repeating: "1", count: 40))","type":"tree"},\
      {"mode":"100644","path":"src/a.ts","sha":"41715495f45f651e6cf7d38f58a3d512abcfa440","size":19,"type":"blob"}]}
      """
    return [
      "\(api)/commits/main": Array(commit.utf8),
      "\(api)/git/trees/\(commit)?recursive=1": Array(tree.utf8),
      "\(raw)/README.md": Array("hi\n".utf8),
      "\(raw)/src/a.ts": Array("export const a = 1\n".utf8),
    ]
  }()

  var urls: [String] { lock.withLock { log.map(\.url) } }
  var auths: [String?] { lock.withLock { log.map(\.auth) } }

  func fetch(_ url: String, _ headers: [String: String]) async throws -> (UInt16, [UInt8]) {
    lock.withLock { log.append((url, headers["Authorization"])) }
    try await Task.sleep(nanoseconds: 1_000_000)
    return replies[url].map { (200, $0) } ?? (404, Array("Not Found".utf8))
  }
}

@Test func githubRepositoriesPinAndPreloadAtAnAsyncCreate() async throws {
  let recorded = RecordedGitHub()
  let repo = GitHub(
    Repository(owner: "wevm", repo: "demo", ref: "main", preload: ["*.md"]), fetch: recorded.fetch)
  let sandbox = try await Sandbox.create(Create(tools: [fs(mounts: ["/repo": repo])], cwd: "/repo"))
  // Create pinned the commit, loaded the tree, and preloaded the README.
  let (api, raw, commit) = (RecordedGitHub.api, RecordedGitHub.raw, RecordedGitHub.commit)
  #expect(recorded.urls == ["\(api)/commits/main", "\(api)/git/trees/\(commit)?recursive=1", "\(raw)/README.md"])
  #expect(try await sandbox.fs.readdir(".") == ["README.md", "src"])
  #expect(try await sandbox.fs.readFile("README.md", encoding: "utf8") == "hi\n")
  #expect(try await sandbox.fs.readFile("src/a.ts", encoding: "utf8") == "export const a = 1\n")
  #expect(try await sandbox.fs.readFile("src/a.ts", encoding: "utf8") == "export const a = 1\n")
  #expect(recorded.urls.count == 4)
  try await sandbox.fs.writeFile("README.md", "edited")
  let changes = try await sandbox.fs.changes("/repo")
  #expect(changes.version == commit)
  #expect(changes.files == ["/README.md": Array("edited".utf8)])

  // A missing repository fails create, and a token travels as a bearer header.
  let missing = RecordedGitHub()
  let gone = GitHub(Repository(owner: "wevm", repo: "gone", token: "t0k"), fetch: missing.fetch)
  await #expect(throws: HostError.notFound) {
    try await Sandbox.create(Create(tools: [fs(mounts: ["/gone": gone])]))
  }
  #expect(missing.urls == ["https://api.github.com/repos/wevm/gone/commits/HEAD"])
  #expect(missing.auths == ["Bearer t0k"])
}
