import CZembed
import Foundation

/// Naming `read` or `write` replaces both file lists. Nil `env` and `net` inherit.
public struct Permissions: Sendable {
  public var read: [String]?
  public var write: [String]?
  /// Keep only these variable names.
  public var env: [String]?
  /// Exact hostnames that guest `fetch` may reach through `network`.
  public var net: [String]?

  public init(read: [String]? = nil, write: [String]? = nil, env: [String]? = nil, net: [String]? = nil) {
    self.read = read
    self.write = write
    self.env = env
    self.net = net
  }

  var json: Json {
    var fields: JsonObject = [:]
    if let read { fields["read"] = .array(read.map { .string($0) }) }
    if let write { fields["write"] = .array(write.map { .string($0) }) }
    if let env { fields["env"] = .array(env.map { .string($0) }) }
    if let net { fields["net"] = .array(net.map { .string($0) }) }
    return .object(fields)
  }
}

/// Replaces `Date` and `performance.now()` in every run. Both readers return milliseconds.
public struct Clock: Sendable {
  public var wall: @Sendable () -> Double
  public var monotonic: @Sendable () -> Double

  public init(wall: @escaping @Sendable () -> Double, monotonic: @escaping @Sendable () -> Double) {
    self.wall = wall
    self.monotonic = monotonic
  }
}

/// Replaces `Math.random()` and crypto bytes in every run. `bytes` returns false on failure.
public struct Random: Sendable {
  public var number: (@Sendable () -> Double)?
  public var bytes: @Sendable (inout [UInt8]) -> Bool

  public init(number: (@Sendable () -> Double)? = nil, bytes: @escaping @Sendable (inout [UInt8]) -> Bool) {
    self.number = number
    self.bytes = bytes
  }
}

/// Private files that outlive a runtime. Keep the store until every runtime on it closes.
public final class Store: @unchecked Sendable {
  let raw: OpaquePointer

  private init(raw: OpaquePointer) { self.raw = raw }

  /// A store in this process's memory. Each store starts empty.
  public static func memory() throws -> Store {
    var raw: OpaquePointer?
    try Core.check(zembed_store_memory(&raw))
    return Store(raw: raw!)
  }

  /// A store in the SQLite database at `path`, which outlives the process. `key` authenticates
  /// each stored head and block, so a reopen needs the same 32 bytes.
  public static func sqlite(path: String, key: [UInt8]) throws -> Store {
    guard key.count == 32 else { throw HostError.unsupported }
    var raw: OpaquePointer?
    let status = key.withUnsafeBufferPointer { secret in
      path.withCString { zembed_store_open($0, secret.baseAddress, &raw) }
    }
    try Core.check(status)
    return Store(raw: raw!)
  }

  deinit { zembed_store_release(raw) }
}

/// A view's effective grants.
public struct Capabilities: Sendable, Equatable {
  public var cwd: String?
  public var read: [String]?
  public var write: [String]?
  public var fuel: UInt64
  public var memoryBytes: UInt32
  public var env: [String]
  public var net: [String]
  public var languages: [String]
  /// Custom tool names in registration order.
  public var tools: [String]

  init(_ json: Json) {
    let names = { (value: Json?) in (value?.array ?? []).compactMap(\.string) }
    cwd = json["cwd"]?.string
    read = json["permissions"]?["read"].map { names($0) }
    write = json["permissions"]?["write"].map { names($0) }
    fuel = UInt64(json["limits"]?["fuel"]?.number ?? 0)
    memoryBytes = UInt32(json["limits"]?["memoryBytes"]?.number ?? 0)
    env = names(json["env"])
    net = names(json["net"])
    languages = names(json["languages"])
    tools = names(json["tools"])
  }
}

/// A runtime's tools, files, grants and sources.
public struct Create: Sendable {
  /// Keeps private files, edit receipts and network receipts across `restore`.
  public var store: Store? = nil
  /// Names the machine in the store. Defaults to `default` with a store.
  public var id: String? = nil
  public var tools: [Tool] = []
  /// Files the private volume starts with.
  public var files: [(path: String, data: [UInt8])] = []
  public var cwd: String? = nil
  public var permissions: Permissions? = nil
  public var fuel: UInt64? = nil
  public var memoryBytes: UInt32? = nil
  /// Variables that Node runs read from `process.env`. The host's environment never leaks in.
  public var env: [String: String] = [:]
  public var clock: Clock? = nil
  public var random: Random? = nil

  public init(
    store: Store? = nil, id: String? = nil,
    tools: [Tool] = [], files: [(path: String, data: [UInt8])] = [], cwd: String? = nil,
    permissions: Permissions? = nil, fuel: UInt64? = nil, memoryBytes: UInt32? = nil,
    env: [String: String] = [:], clock: Clock? = nil, random: Random? = nil
  ) {
    self.store = store
    self.id = id
    self.tools = tools
    self.files = files
    self.cwd = cwd
    self.permissions = permissions
    self.fuel = fuel
    self.memoryBytes = memoryBytes
    self.env = env
    self.clock = clock
    self.random = random
  }

  func json(lite: Bool, restore: Bool) -> Json {
    var limits: JsonObject = [:]
    if let fuel { limits["fuel"] = .number(Double(fuel)) }
    if let memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
    var fields: JsonObject = [
      "tools": .array(tools.map(\.json)),
      "files": .array(files.indices.map { ["path": .string(files[$0].path), "slot": .number(Double($0))] }),
      "limits": .object(limits),
      "env": .array(env.keys.sorted().map { ["name": .string($0), "value": .string(env[$0]!)] }),
      "lite": .bool(lite), "restore": .bool(restore),
    ]
    if let cwd { fields["cwd"] = .string(cwd) }
    if let permissions { fields["permissions"] = permissions.json }
    if let id { fields["id"] = .string(id) }
    return .object(fields)
  }
}

/// Narrows a view. Each omitted list inherits its parent, and an empty list disables it.
public struct Scope: Sendable {
  public var cwd: String? = nil
  public var permissions: Permissions? = nil
  public var tools: [String]? = nil
  public var fuel: UInt64? = nil
  public var memoryBytes: UInt32? = nil

  public init(
    cwd: String? = nil, permissions: Permissions? = nil, tools: [String]? = nil, fuel: UInt64? = nil,
    memoryBytes: UInt32? = nil
  ) {
    self.cwd = cwd
    self.permissions = permissions
    self.tools = tools
    self.fuel = fuel
    self.memoryBytes = memoryBytes
  }

  var json: Json {
    var limits: JsonObject = [:]
    if let fuel { limits["fuel"] = .number(Double(fuel)) }
    if let memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
    var fields: JsonObject = ["limits": .object(limits)]
    if let cwd { fields["cwd"] = .string(cwd) }
    if let permissions { fields["permissions"] = permissions.json }
    if let tools { fields["tools"] = .array(tools.map { .string($0) }) }
    return .object(fields)
  }
}

/// Options of one fresh run.
public struct Exec: Sendable {
  /// Names this run. Every operation ID of its calls starts with it, and a rerun on a stored
  /// runtime returns saved `fetch` replies. Defaults to 16 random hex digits, or to an ID under
  /// the calling action's `operationId`.
  public var id: String? = nil
  /// Immutable JSON for this run alone, read as `context` from `zembed:cell`.
  public var context: Json? = nil
  /// Single-use binary inputs, read with `bytes.take(name)` from `zembed:cell`.
  public var bytes: [String: [UInt8]] = [:]
  public var tools: [String]? = nil
  public var fuel: UInt64? = nil
  public var memoryBytes: UInt32? = nil
  /// Receives each event once in emission order, including `cell.emit` messages.
  public var onEvent: (@Sendable (Event) -> Void)? = nil

  public init(
    id: String? = nil, context: Json? = nil, bytes: [String: [UInt8]] = [:], tools: [String]? = nil,
    fuel: UInt64? = nil, memoryBytes: UInt32? = nil, onEvent: (@Sendable (Event) -> Void)? = nil
  ) {
    self.id = id
    self.context = context
    self.bytes = bytes
    self.tools = tools
    self.fuel = fuel
    self.memoryBytes = memoryBytes
    self.onEvent = onEvent
  }

  var json: Json {
    var limits: JsonObject = [:]
    if let fuel { limits["fuel"] = .number(Double(fuel)) }
    if let memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
    var fields: JsonObject = ["limits": .object(limits), "bytes": handles(bytes)]
    if let id { fields["id"] = .string(id) }
    if let context { fields["context"] = context }
    if let tools { fields["tools"] = .array(tools.map { .string($0) }) }
    return .object(fields)
  }
}

func handles(_ bytes: [String: [UInt8]]) -> Json {
  .object(JsonObject(bytes.sorted { $0.key < $1.key }.map { ($0.key, .string(Base64.encode($0.value))) }))
}

/// The C ABI's view of the host: synchronous actions, the clock and random sources. The runtime
/// keeps it alive, and the core reaches it through its address.
final class HostBox: @unchecked Sendable {
  let sync: [String: SyncHandler]
  let clock: Clock?
  let random: Random?
  /// The fs tool's `backend`, or its mounts in order.
  let backends: [any Backend]
  /// The answers async backends still owe.
  let loads = Loads()
  /// The last synchronous reply, which the core copies before the next call.
  var reply: [UInt8] = []

  init(create: Create) {
    var sync: [String: SyncHandler] = [:]
    for tool in create.tools {
      guard case .custom(let name, let actions) = tool.kind else { continue }
      for action in actions { if let handler = action.sync { sync["\(name).\(action.name)"] = handler } }
    }
    self.sync = sync
    clock = create.clock
    random = create.random
    var backends: [any Backend] = []
    for tool in create.tools {
      guard case .fs(_, let backend, let mounts) = tool.kind else { continue }
      backends += backend.map { [$0] } ?? mounts.map(\.backend)
    }
    self.backends = backends
  }

  static func of(_ context: UnsafeMutableRawPointer?) -> HostBox {
    Unmanaged<HostBox>.fromOpaque(context!).takeUnretainedValue()
  }

  func host() -> zembed_host {
    var host = zembed_host()
    host.size = UInt32(MemoryLayout<zembed_host>.size)
    host.context = Unmanaged.passUnretained(self).toOpaque()
    if clock != nil {
      host.wall = { HostBox.of($0).clock!.wall() }
      host.monotonic = { HostBox.of($0).clock!.monotonic() }
    }
    if let random {
      if random.number != nil { host.number = { HostBox.of($0).random!.number!() } }
      host.bytes = { context, out, len in
        var bytes = [UInt8](repeating: 0, count: len)
        guard HostBox.of(context).random!.bytes(&bytes) else { return false }
        bytes.withUnsafeBufferPointer { out!.update(from: $0.baseAddress!, count: len) }
        return true
      }
    }
    if !backends.isEmpty {
      host.backend = { context, op, path, pathLength, arg, argLength, sink in
        let box = HostBox.of(context)
        guard
          let name = String(
            bytes: UnsafeBufferPointer(start: path, count: Int(pathLength)), encoding: .utf8)
        else { return UInt32(ZEMBED_BACKEND_STORAGE) }
        let bytes = arg.map { Array(UnsafeBufferPointer(start: $0, count: Int(argLength))) } ?? []
        return serve(box.backends, loads: box.loads, op: op, path: name, arg: bytes, sink: sink)
      }
    }
    host.sync_tool = { context, name, input, reply in
      let box = HostBox.of(context)
      let qualified = String(decoding: UnsafeBufferPointer(start: name.ptr, count: name.len), as: UTF8.self)
      let text = Data(UnsafeBufferPointer(start: input.ptr, count: input.len))
      var failed: Int32 = 0
      var answer: String
      do {
        answer = try box.sync[qualified]!(Json(parsing: text) ?? .null).text
      } catch let error as ToolError {
        failed = 1
        answer = error.message
      } catch {
        // The core writes the text of a failure without a message.
        failed = 2
        answer = ""
      }
      box.reply = Array(answer.utf8)
      box.reply.withUnsafeBufferPointer { reply!.pointee = zembed_str(ptr: $0.baseAddress, len: $0.count) }
      return failed
    }
    return host
  }
}

// What every view of one runtime shares: its handlers, transport and the drivers to wake on close.
final class Shared: @unchecked Sendable {
  let host: HostBox
  let actions: [String: ActionHandler]
  let transport: Transport?
  private let lock = NSLock()
  private var drivers: [UUID: @Sendable () -> Void] = [:]

  init(create: Create) {
    host = HostBox(create: create)
    var actions: [String: ActionHandler] = [:]
    var transport: Transport?
    for tool in create.tools {
      switch tool.kind {
      case .custom(let name, let specs):
        // A host's `invoke` of a sync action runs its handler as an async one, as Rust's does.
        for spec in specs {
          if let handler = spec.handler { actions["\(name).\(spec.name)"] = handler }
          if let sync = spec.sync { actions["\(name).\(spec.name)"] = { _, input in try sync(input) } }
        }
      case .network(let send): transport = send
      default: break
      }
    }
    self.actions = actions
    self.transport = transport
  }

  func register(_ wake: @escaping @Sendable () -> Void) -> UUID {
    let id = UUID()
    lock.withLock { drivers[id] = wake }
    return id
  }

  func unregister(_ id: UUID) {
    _ = lock.withLock { drivers.removeValue(forKey: id) }
  }

  /// Close and revocation end runs at their next step, so every waiting driver steps again.
  func wakeAll() {
    for wake in lock.withLock({ Array(drivers.values) }) { wake() }
  }
}

/// A view's handle, released when the last copy of the view goes.
final class Handle: @unchecked Sendable {
  let raw: OpaquePointer
  let shared: Shared
  /// The owner handle outlives every view, since each view's run borrows the runtime.
  let owner: Handle?
  /// The owner keeps its store until the runtime goes.
  let store: Store?

  init(raw: OpaquePointer, shared: Shared, owner: Handle?, store: Store? = nil) {
    self.raw = raw
    self.shared = shared
    self.owner = owner
    self.store = store
  }

  deinit {
    // An answer that lands after the owner goes finds no runtime.
    if owner == nil { shared.host.loads.close() }
    zembed_runtime_release(raw)
  }

  /// Runs `call` again, up to the bound, while it waits on backend answers.
  func pended<T>(_ call: () throws -> T) async throws -> T {
    var tries: UInt64 = 0
    while true {
      do {
        return try call()
      } catch HostError.pending where tries < Bounds.maxBackendRetries {
        tries += 1
        await shared.host.loads.loaded()
      }
    }
  }
}

/// An embeddable JavaScript runtime with scoped tools and limits.
public final class Runtime: @unchecked Sendable {
  let handle: Handle
  /// Fresh runs, cells and sessions.
  public let js: JavaScript
  /// The private files.
  public let fs: Files
  /// The shell on the private files.
  public let sh: Shell
  /// Python on the private files.
  public let py: Python
  /// The network receipts in the store.
  public let net: Net
  /// The machine's name in the store, or nil without one.
  public let id: String?

  /// Creates a runtime, then prepares each GitHub repository: pins its commit, loads its file
  /// list and loads its preloaded files. Creation throws for invalid registrations, refused
  /// images and a missing repository.
  public static func create(_ options: Create = Create()) async throws -> Runtime {
    try await Runtime(options, lite: false, restore: false).prepared(options)
  }

  /// Opens the runtime's stored files, then prepares each GitHub repository.
  public static func restore(_ options: Create) async throws -> Runtime {
    try await Runtime(options, lite: false, restore: true).prepared(options)
  }

  /// Creates a runtime without the lazy libraries, then prepares each GitHub repository.
  public static func createLite(_ options: Create = Create()) async throws -> Runtime {
    try await Runtime(options, lite: true, restore: false).prepared(options)
  }

  /// Opens the stored files without the lazy libraries, then prepares each GitHub repository.
  public static func restoreLite(_ options: Create) async throws -> Runtime {
    try await Runtime(options, lite: true, restore: true).prepared(options)
  }

  // A synchronous open already prepared each repository whose fetch answered at once.
  private func prepared(_ options: Create) async throws -> Runtime {
    if options.repositories { try await fs.call("prepare", .object([:])) }
    return self
  }

  /// A runtime with one tool besides JavaScript.
  public static func with(_ tool: Tool) async throws -> Runtime {
    try await create(Create(tools: [tool]))
  }

  private init(_ options: Create, lite: Bool, restore: Bool) throws {
    let shared = Shared(create: options)
    var host = shared.host.host()
    var raw: OpaquePointer?
    // Each file's bytes go to the core by slot, as spans of one joined array.
    let joined = options.files.flatMap(\.data)
    let status = joined.withUnsafeBufferPointer { bytes in
      var at = 0
      let slots = options.files.map { file in
        defer { at += file.data.count }
        return zembed_str(ptr: bytes.baseAddress.map { $0 + at }, len: file.data.count)
      }
      return slots.withUnsafeBufferPointer { list in
        host.files = list.baseAddress
        host.files_len = UInt32(list.count)
        return Core.with(options.json(lite: lite, restore: restore).text) { text in
          zembed_runtime_open(text, &host, options.store?.raw, &raw)
        }
      }
    }
    try Core.check(status)
    handle = Handle(raw: raw!, shared: shared, owner: nil, store: options.store)
    shared.host.loads.open(raw!)
    js = JavaScript(handle: handle)
    fs = Files(handle: handle)
    sh = Shell(handle: handle)
    py = Python(handle: handle)
    net = Net(handle: handle)
    let named = try Core.buffer { zembed_runtime_id(raw, $0) }
    if case .string(let name) = Json(parsing: Data(named)) { id = name } else { id = nil }
  }

  /// A narrower view of this runtime.
  public func scope(_ options: Scope) throws -> View {
    try View.scope(handle, options)
  }

  /// The TypeScript declaration of the tools the runtime grants.
  public func declarations() throws -> String {
    String(decoding: try Core.buffer { zembed_runtime_declarations(handle.raw, $0) }, as: UTF8.self)
  }

  /// Invokes a qualified action such as `market.price` with this view's grants.
  /// Nested actions share 256 calls, 16 levels and 64 MiB of JSON inputs and replies.
  public func invoke(_ name: String, _ input: Json? = nil) async throws -> Json {
    try await Invoker.invoke(handle, name, input)
  }

  /// The effective grants of this view.
  public func capabilities() throws -> Capabilities {
    Capabilities(Json(parsing: Data(try Core.buffer { zembed_runtime_capabilities(handle.raw, $0) })) ?? .null)
  }

  /// Stops every run and refuses later calls.
  public func close() {
    zembed_runtime_close(handle.raw)
    handle.shared.wakeAll()
  }
}

/// A scoped view of a runtime, such as an action's invocation view.
public struct View: Sendable {
  let handle: Handle
  public let js: Scoped
  public let fs: Files
  public let sh: Shell
  public let py: Python

  init(handle: Handle) {
    self.handle = handle
    js = Scoped(handle: handle)
    fs = Files(handle: handle)
    sh = Shell(handle: handle)
    py = Python(handle: handle)
  }

  static func scope(_ parent: Handle, _ options: Scope) throws -> View {
    var raw: OpaquePointer?
    let status = Core.with(options.json.text) { zembed_runtime_scope(parent.raw, $0, &raw) }
    try Core.check(status)
    return View(handle: Handle(raw: raw!, shared: parent.shared, owner: parent.owner ?? parent))
  }

  /// A narrower view of this view.
  public func scope(_ options: Scope) throws -> View {
    try View.scope(handle, options)
  }

  /// The TypeScript declaration of the tools this view grants.
  public func declarations() throws -> String {
    String(decoding: try Core.buffer { zembed_runtime_declarations(handle.raw, $0) }, as: UTF8.self)
  }

  /// Invokes a qualified action such as `market.price` with this view's grants.
  /// Nested actions share 256 calls, 16 levels and 64 MiB of JSON inputs and replies.
  public func invoke(_ name: String, _ input: Json? = nil) async throws -> Json {
    try await Invoker.invoke(handle, name, input)
  }

  /// The effective grants of this view.
  public func capabilities() throws -> Capabilities {
    Capabilities(Json(parsing: Data(try Core.buffer { zembed_runtime_capabilities(handle.raw, $0) })) ?? .null)
  }

  /// Closes this view and its descendants, leaving siblings and the owner live.
  public func revoke() {
    zembed_runtime_revoke(handle.raw)
    handle.shared.wakeAll()
  }
}

/// A finished shell script.
public struct ShellResult: Sendable, Equatable {
  public var exitCode: UInt8
  public var stdout: String
  public var stderr: String
}

/// The shell on a view's private files.
public struct Shell: Sendable {
  let handle: Handle

  /// Runs `source` to its end as `sh -c` runs it.
  public func exec(_ source: String) async throws -> ShellResult {
    let json = try await Script.run(handle) { job in
      Core.with(source) { text in zembed_runtime_sh(handle.raw, text, &job) }
    }
    return ShellResult(
      exitCode: UInt8(json["exitCode"]?.number ?? 0), stdout: json["stdout"]?.string ?? "",
      stderr: json["stderr"]?.string ?? "")
  }

  /// Reports each command `source` can run on the view, without running any, through the
  /// parser that runs it. `spawn` and `exec` give the same verdicts. `hostCommands` lists the
  /// commands `ScriptOptions.hostCommands` leaves to the host, which report as `unknown`. A
  /// view without `sh` throws `denied`, and a list with `exec` throws `unsupported`.
  public func inspect(_ source: String, exec: Bool = false, hostCommands: [String] = []) throws
    -> Inspection
  {
    let options = Json.object([
      "exec": .bool(exec), "hostCommands": .array(hostCommands.map(Json.string)),
    ])
    let bytes = try Core.with(source) { text in
      try Core.with(options.text) { options in
        try Core.buffer { zembed_runtime_sh_inspect(handle.raw, text, options, $0) }
      }
    }
    return try JSONDecoder().decode(Inspection.self, from: Data(bytes))
  }
}

/// What `Shell.inspect` reports of a script.
public struct Inspection: Sendable, Equatable, Decodable {
  /// False when a syntax error ends the script before its end.
  public var complete: Bool
  /// Whether the whole script can run here: it parses, no command is dynamic or unknown,
  /// every utility takes its arguments, and the grants allow every path and URL.
  public var runnable: Bool
  /// Where parsing stops, or nil.
  public var syntax: SyntaxStop?
  /// The commands the script can run, in source order.
  public var commands: [Command]

  /// Where a script stops parsing, with the token bash names.
  public struct SyntaxStop: Sendable, Equatable, Decodable {
    public var line: UInt32
    public var token: String
  }

  /// What runs a command. `utility` includes Python on a view that grants it. `unknown` is
  /// the host: `spawn` sends it as `sh.command`, and
  /// `exec` ends it with status 127. `dynamic` is a command only a run can resolve.
  public enum Kind: String, Sendable, Decodable {
    case builtin, function, utility, tool, unknown, dynamic, redirection
  }

  /// Why a command is `dynamic`.
  public enum Reason: String, Sendable, Decodable {
    case expansion, function, alias, script, path, directory, files, search, eval, nested
    case posix, syntax
  }

  /// A file a redirection opens. `allowed` is nil when the path expands.
  public struct PathCheck: Sendable, Equatable, Decodable {
    public var path: String
    /// "read" or "write".
    public var access: String
    public var allowed: Bool?
  }

  /// A URL among a command's static arguments, and whether the network grant names its host.
  public struct UrlCheck: Sendable, Equatable, Decodable {
    public var url: String
    public var allowed: Bool
  }

  /// One command a script can run.
  public struct Command: Sendable, Equatable, Decodable {
    public var line: UInt32
    /// Nil when the name comes from an expansion.
    public var name: String?
    /// The arguments after quote removal, or nil when any word expands.
    public var argv: [String]?
    public var kind: Kind
    public var reason: Reason?
    /// Whether the utility takes its arguments, or nil when no utility checks them.
    public var options: Bool?
    public var paths: [PathCheck]
    public var urls: [UrlCheck]
  }
}

/// A finished Python run.
public struct PythonResult: Sendable, Equatable {
  /// 0 at the end of the source, 1 after an uncaught exception, or the code of `sys.exit`.
  public var exitCode: UInt8
  public var stdout: String
  /// Standard error, with the traceback of an uncaught exception.
  public var stderr: String
}

/// Python on a view's private files.
public struct Python: Sendable {
  let handle: Handle

  /// Runs `source` to its end as `python -c` runs it. `stdin` is the text `sys.stdin` reads,
  /// and `argv` follows `-c` in `sys.argv`, at most 15 entries.
  public func exec(_ source: String, stdin: String = "", argv: [String] = []) async throws -> PythonResult {
    let options = Json.object(["stdin": .string(stdin), "argv": .array(argv.map { .string($0) })]).text
    let json = try await Script.run(handle) { job in
      Core.with(source) { text in
        Core.with(options) { input in zembed_runtime_py(handle.raw, text, input, &job) }
      }
    }
    return PythonResult(
      exitCode: UInt8(json["exitCode"]?.number ?? 0), stdout: json["stdout"]?.string ?? "",
      stderr: json["stderr"]?.string ?? "")
  }
}

/// A hop whose reply an earlier owner lost.
public struct Uncertain: Sendable, Equatable {
  /// The stable effect ID: hex SHA-256 of the run name, fetch call and hop.
  public var id: String
  /// The run name. Receipts an older SDK wrote lack it and the fields below.
  public var run: String?
  /// The fetch call's position in the run, from 0.
  public var sequence: UInt32?
  /// The fetch call's hop: 0 for the request, then one per redirect.
  public var hop: UInt8?
  public var url: String?
  /// The generation of the owner that claimed it. Each takeover raises it by one.
  public var generation: UInt64

  public init(
    id: String, run: String? = nil, sequence: UInt32? = nil, hop: UInt8? = nil,
    url: String? = nil, generation: UInt64
  ) {
    self.id = id
    self.run = run
    self.sequence = sequence
    self.hop = hop
    self.url = url
    self.generation = generation
  }

  init(_ json: Json) {
    id = json["id"]?.string ?? ""
    run = json["run"]?.string
    sequence = json["sequence"]?.number.map { UInt32($0) }
    hop = json["hop"]?.number.map { UInt8($0) }
    url = json["url"]?.string
    generation = UInt64(json["generation"]?.number ?? 0)
  }
}

/// The owner's network receipts. A named run claims each hop in the store before the transport
/// sends it and saves the reply before the script reads it. A hop whose owner died between the
/// two stays uncertain until the host settles it from the provider's own records.
public struct Net: Sendable {
  let handle: Handle

  /// Lists the hops whose reply an owner lost before a newer owner took over. The live owner's
  /// own claims are absent, since they may still finish. Throws `unsupported` without a store
  /// and a network tool.
  public func uncertain() throws -> [Uncertain] {
    let bytes = try Core.with("uncertain") { action in
      try Core.with("") { input in try Core.buffer { zembed_runtime_net(handle.raw, action, input, $0) } }
    }
    guard case .array(let items) = Json(parsing: Data(bytes)) else { throw HostError.corrupt }
    return items.map(Uncertain.init)
  }

  /// Settles one uncertain hop with the provider's reply, or nil when the request never reached
  /// it, so the next run may send it. Throws `notFound` for an unknown hop, `alreadyExists` for
  /// a settled one and `denied` for a hop this owner claimed.
  public func reconcile(_ id: String, _ reply: Response?) throws {
    let settled: Json = reply.map { reply in
      var fields: JsonObject = [
        "status": .number(Double(reply.status)), "body": .string(Base64.encode(reply.body)),
      ]
      if !reply.location.isEmpty { fields["location"] = .string(reply.location) }
      return .object(fields)
    } ?? .null
    let input = Json.object(["id": .string(id), "reply": settled])
    _ = try Core.with("reconcile") { action in
      try Core.with(input.text) { input in
        try Core.buffer { zembed_runtime_net(handle.raw, action, input, $0) }
      }
    }
  }
}

enum Script {
  /// Runs a shell or Python job to `{exitCode, stderr, stdout}`. Its only work is the loads
  /// of lazy files, which the driver settles once their answers land.
  static func run(_ handle: Handle, _ start: (inout OpaquePointer?) -> Int32) async throws -> Json {
    let job: OpaquePointer = try await handle.pended {
      var job: OpaquePointer?
      let status = start(&job)
      if let error = hostError(status) { throw error }
      return job!
    }
    defer { zembed_job_release(job) }
    let stop: Driver.Stop
    do {
      stop = try await Driver.run(job, handle: handle, onEvent: nil)
    } catch RunError.cancelled {
      throw HostError.closed
    }
    guard case .done(let result) = stop else { throw HostError.unsupported }
    return result
  }
}

enum Invoker {
  static func invoke(_ handle: Handle, _ name: String, _ input: Json?) async throws -> Json {
    var job: OpaquePointer?
    let status = Core.with(name) { text in
      Core.with(input?.text ?? "") { zembed_runtime_invoke(handle.raw, text, $0, &job) }
    }
    if let error = hostError(status) { throw error }
    defer { zembed_job_release(job!) }
    // The core reports a closed view or an exhausted budget as the step's status. Task
    // cancellation closes the call, as a dropped future does in Rust.
    let stop: Driver.Stop
    do {
      stop = try await Driver.run(job!, handle: handle, onEvent: nil)
    } catch RunError.cancelled {
      throw HostError.closed
    }
    guard case .done(let result) = stop else { throw HostError.unsupported }
    if let message = result["message"]?.string { throw HostError.action(message) }
    return result["value"] ?? .null
  }
}
