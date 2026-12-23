// The Swift host paths that tests/sdk/parity.ts does not reach: events, close, cancellation,
// invocation views, action errors, run stops, views and manual timers. Synchronous actions and
// fetch need a web image, which the Network and Providers examples cover.
import Foundation
import Testing
import Zembed

final class Recorder: @unchecked Sendable {
  private let lock = NSLock()
  private var items: [Event] = []
  func add(_ event: Event) { lock.withLock { items.append(event) } }
  var events: [Event] { lock.withLock { items } }
}

@Test func execAndSessionReportEvents() async throws {
  let sandbox = try await Sandbox.create()
  let fresh = Recorder()
  let run = try await sandbox.js.exec("text(1); console.log('a'); 6 * 7", Exec(onEvent: fresh.add))
  #expect(run.value == 42)
  #expect(fresh.events == [.output(.text("1")), .log(Log(level: .log, text: "a"))])

  // A listener sees only its kind, before the turn's own hook, and stops when released.
  let session = try sandbox.js.session.create()
  let texts = Recorder()
  let own = Recorder()
  var subscription: Subscription? = session.on(.text, texts.add)
  _ = try await session.exec("text(2); console.log('b')", TurnOptions(onEvent: own.add))
  #expect(texts.events == [.output(.text("2"))])
  #expect(own.events.count == 2)
  withExtendedLifetime(subscription) {}
  subscription = nil
  _ = try await session.exec("text(3)")
  #expect(texts.events == [.output(.text("2"))])
}

@Test(.timeLimit(.minutes(1))) func closeEndsARunWaitingOnAnAction() async throws {
  let started = AsyncStream<Void>.makeStream()
  let sandbox = try await Sandbox.with(
    tool("slow").action("wait") { _, _ in
      started.continuation.yield()
      try await Task.sleep(nanoseconds: 60_000_000_000)
      return nil
    })
  let run = Task { try await sandbox.js.exec("await tools.slow.wait(); text('late')") }
  var waits = started.stream.makeAsyncIterator()
  _ = await waits.next()
  sandbox.close()
  await #expect(throws: (any Error).self) { try await run.value }
  await #expect(throws: HostError.closed) { try await sandbox.fs.readdir(".") }
}

@Test func cancellingTheTaskCancelsTheRun() async throws {
  let sandbox = try await Sandbox.create()
  let run = Task { try await sandbox.js.exec("await new Promise(r => setTimeout(r, 60000))") }
  try await Task.sleep(nanoseconds: 50_000_000)
  run.cancel()
  await #expect(throws: RunError.cancelled) { try await run.value }
  // The sandbox stays usable after a cancelled run.
  #expect(try await sandbox.js.exec("1 + 1").value == 2)
}

@Test func aGuestReadsANestedRunsValueOnTheLinkedImage() async throws {
  // A nested realm shares its parent's frozen image, so even Node with Intl fits it.
  let sandbox = try await Sandbox.create()
  #expect(try await sandbox.js.exec("return (await tools.js.exec('2*21')).value").value == 42)
}

@Test func anActionReadsFilesThroughItsInvocationView() async throws {
  let sandbox = try await Sandbox.create(
    Create(
      tools: [
        javascript(),
        tool("ledger").action("total") { invocation, input in
          #expect(invocation.name == "ledger.total")
          #expect(input == ["file": "prices.txt"])
          let text = try await invocation.sandbox.fs.readFile("prices.txt", encoding: "utf8")
          return .number(text.split(separator: ",").compactMap { Double($0) }.reduce(0, +))
        },
      ],
      files: [("/work/prices.txt", Array("20,22".utf8))]))
  let run = try await sandbox.js.exec("await tools.ledger.total({ file: 'prices.txt' })")
  #expect(run.value == 42)
}

@Test func actionErrorsRejectTheGuestPromise() async throws {
  let sandbox = try await Sandbox.with(
    tool("market")
      .action("price") { _, _ in throw ToolError("closed for the day") }
      .action("quote") { _, _ in throw CancellationError() })
  let run = try await sandbox.js.exec(
    """
    const a = await tools.market.price().catch(e => e.message)
    const b = await tools.market.quote().catch(e => e.message)
    text([a, b])
    """)
  // Only a ToolError's text reaches the guest. Other errors keep their detail private.
  #expect(run.output == [.text(#"["closed for the day","Tool failed"]"#)])
}

@Test func runStopsKeepTheirOutput() async throws {
  let sandbox = try await Sandbox.create(Create(fuel: 1_000_000))
  do {
    _ = try await sandbox.js.exec("text('before'); for (;;) {}")
    Issue.record("expected a fuel stop")
  } catch RunError.limited(let limit, let output, _, _) {
    #expect(limit == .fuel)
    #expect(output == [.text("before")])
  }
  do {
    _ = try await sandbox.js.exec("text('a'); throw new Error('boom')")
    Issue.record("expected a failure")
  } catch RunError.failed(let error, let output, _, _) {
    #expect(error.message == "Error: boom")
    #expect(output == [.text("a")])
  }
}

@Test func revokeClosesOnlyTheView() async throws {
  let sandbox = try await Sandbox.create()
  let view = try sandbox.scope(Scope(tools: ["js"]))
  let sibling = try sandbox.scope(Scope())
  view.revoke()
  await #expect(throws: HostError.closed) { try await view.js.exec("1") }
  #expect(try await sibling.js.exec("2").value == 2)
  // A view without fs cannot read files, and the owner still can.
  await #expect(throws: HostError.denied) { try await sibling.scope(Scope(tools: ["js"])).fs.readdir(".") }
  #expect(try await sandbox.fs.readdir(".") == [])
}

@Test func shellInspectRunsNothingAndNeedsTheShell() async throws {
  let sandbox = try await Sandbox.create(Create(tools: [fs(), sh()]))
  // The redirection's file never appears, since inspection runs nothing.
  let report = try sandbox.sh.inspect("echo x > /work/out")
  #expect(report.runnable)
  #expect(report.commands.map(\.kind) == [.builtin])
  await #expect(throws: (any Error).self) { try await sandbox.fs.readFile("/work/out", encoding: "utf8") }
  #expect(throws: HostError.denied) { try sandbox.scope(Scope(tools: ["fs"])).sh.inspect("true") }
}

@Test func shellInspectFollowsSpawnOrExecForPython() async throws {
  let sandbox = try await Sandbox.create(Create(tools: [fs(), sh(), python()]))
  let source = "python3 -V || python3 -c 'print(6 * 7)'"
  // Spawn runs `python3 -c` in the sandbox, and exec's host answers no command.
  #expect(try sandbox.sh.inspect(source).commands.map(\.kind) == [.unknown, .utility])
  #expect(try sandbox.sh.inspect(source, exec: true).commands.map(\.kind) == [.unknown, .unknown])
  #expect(try await sandbox.sh.exec("python3 -c 'print(6 * 7)'").exitCode == 127)
}

@Test func manualTimersStayPendingForTheHost() async throws {
  let sandbox = try await Sandbox.create()
  let cell = try sandbox.js.spawn("await new Promise(r => setTimeout(r, 5)); text('fired')", SpawnOptions(timers: .manual))
  guard case .timer(let id, let delay)? = cell.state.pending.first else {
    Issue.record("expected a timer")
    return
  }
  #expect(delay == 5)
  #expect(try cell.resolve(id).events == [.output(.text("fired"))])
  #expect(try await cell.next() == nil)
  #expect(try cell.result()?.get().output == [.text("fired")])
}

@Test func aStoreKeepsFilesAcrossRestore() async throws {
  let store = try Store.memory()
  let first = try await Sandbox.create(Create(store: store, tools: [javascript(), fs()]))
  try await first.fs.writeFile("notes.txt", "kept")
  first.close()
  let second = try await Sandbox.restore(Create(store: store, tools: [javascript(), fs()]))
  #expect(try await second.fs.readFile("notes.txt", encoding: "utf8") == "kept")
  let other = try await Sandbox.create(Create(store: store, id: "other", tools: [javascript(), fs()]))
  await #expect(throws: (any Error).self) { try await other.fs.readFile("notes.txt", encoding: "utf8") }
}

@Test func fileBytesCrossTheCoreRaw() async throws {
  let sandbox = try await Sandbox.createLite(Create(tools: [fs()]))
  // Invalid UTF-8 and every byte value survive a write, an append and a read.
  let bytes: [UInt8] = Array(0...255) + [0xff, 0xfe]
  try await sandbox.fs.writeFile("blob", bytes: bytes)
  try await sandbox.fs.appendFile("blob", bytes: [0xc3])
  #expect(try await sandbox.fs.readFile("blob") == bytes + [0xc3])
  #expect(try await sandbox.fs.stat("blob").size == 259)
}

@Test func capabilitiesReportTheViewsGrants() async throws {
  let sandbox = try await Sandbox.create(
    Create(tools: [javascript(), tool("ledger").action("total") { _, _ in .null }], fuel: 1_000_000))
  let view = try sandbox.scope(Scope(tools: ["ledger"], fuel: 5_000))
  let owner = try sandbox.capabilities()
  #expect(owner.fuel == 1_000_000)
  #expect(owner.tools == ["ledger"])
  let narrowed = try view.capabilities()
  #expect(narrowed.fuel == 5_000)
  #expect(narrowed.tools == ["ledger"])
  // A sandbox grants 100 million units of fuel unless its host raises them to 10 billion.
  let plain = try await Sandbox.create(Create())
  #expect(try plain.capabilities().fuel == 100_000_000)
  #expect(throws: HostError.limit) { try plain.scope(Scope(fuel: 100_000_001)) }
  let busy = try await Sandbox.create(Create(fuel: 10_000_000_000))
  #expect(try busy.capabilities().fuel == 10_000_000_000)
}

@Test func invokeRunsAnActionThroughItsInvocationView() async throws {
  let sandbox = try await Sandbox.with(
    tool("market")
      .action("price") { _, input in .number((input["base"]?.number ?? 0) + 1) }
      .action("bundle") { call, _ in
        let run = try await call.sandbox.js.exec("text(2 * await tools.market.price({ base: 20 }))")
        guard case .text(let text)? = run.output.first, let total = Double(text) else {
          throw ToolError("No text output")
        }
        return .number(total)
      }
      .action("closed") { _, _ in throw ToolError("closed for the day") })
  #expect(try await sandbox.invoke("market.price", ["base": 41]) == 42)
  #expect(try await sandbox.invoke("market.bundle") == 42)
  await #expect(throws: HostError.action("closed for the day")) { try await sandbox.invoke("market.closed") }
  await #expect(throws: HostError.denied) { try await sandbox.invoke("market.missing") }
  let view = try sandbox.scope(Scope(tools: []))
  await #expect(throws: HostError.denied) { try await view.invoke("market.price") }
}

final class Counter: @unchecked Sendable {
  private let lock = NSLock()
  private var count = 0
  func add() { lock.withLock { count += 1 } }
  var value: Int { lock.withLock { count } }
}

@Test func aTakeoverFencesTheOldOwnerAndEvidenceSettlesALostReply() async throws {
  let store = try Store.memory()
  let sent = Counter()
  let options = Create(
    store: store,
    tools: [network { _ in sent.add(); throw ToolError("Tool failed") }],
    permissions: Permissions(net: ["api.example.org"]))
  func run(_ sandbox: Sandbox, _ id: String) async throws -> [Output] {
    let source = """
      text(await tools.net.fetch({ url: 'https://api.example.org/lost' })
        .then((r) => r.body, (e) => e.message))
      """
    return try await sandbox.js.exec(source, Exec(id: id)).output
  }
  let first = try await Sandbox.create(options)
  #expect(try await run(first, "job-1") == [.text("Tool failed")])
  #expect(try first.net.uncertain() == [])
  let second = try await Sandbox.restore(options)
  // The takeover fences the first owner's receipts together with its files.
  #expect(try await run(first, "job-2") == [.text("OwnershipLost")])
  let lost = try second.net.uncertain()
  try #require(lost.count == 1)
  #expect(
    lost[0]
      == Uncertain(
        id: lost[0].id, run: "job-1", sequence: 0, hop: 0, url: "https://api.example.org/lost",
        generation: 1))
  #expect(throws: HostError.notFound) {
    try second.net.reconcile(String(repeating: "0", count: 64), nil)
  }
  #expect(throws: HostError.ownershipLost) { try first.net.reconcile(lost[0].id, nil) }
  try second.net.reconcile(lost[0].id, Response(status: 200, body: Array("34".utf8)))
  #expect(throws: HostError.alreadyExists) { try second.net.reconcile(lost[0].id, nil) }
  #expect(try await run(second, "job-1") == [.text("34")])
  #expect(sent.value == 1)
}

@Test func aSqliteStoreKeepsFilesAcrossProcesses() async throws {
  let path = FileManager.default.temporaryDirectory
    .appendingPathComponent("zembed-\(UUID().uuidString).db").path
  defer { try? FileManager.default.removeItem(atPath: path) }
  let key = [UInt8](repeating: 7, count: 32)
  let first = try await Sandbox.create(Create(store: try Store.sqlite(path: path, key: key), tools: [fs()]))
  try await first.fs.writeFile("notes.txt", "kept")
  first.close()
  // A second store on the same file stands for a new process.
  let second = try await Sandbox.restore(Create(store: try Store.sqlite(path: path, key: key), tools: [fs()]))
  #expect(try await second.fs.readFile("notes.txt", encoding: "utf8") == "kept")
  second.close()
  let wrong = [UInt8](repeating: 8, count: 32)
  await #expect(throws: HostError.corrupt) {
    try await Sandbox.restore(Create(store: try Store.sqlite(path: path, key: wrong), tools: [fs()]))
  }
  #expect(throws: HostError.unsupported) { try Store.sqlite(path: path, key: [1]) }
}

/// A backend in memory. A nil value marks a directory.
final class MemoryBackend: Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: [UInt8]?] = [:]

  subscript(path: String) -> [UInt8]?? { lock.withLock { items[path] } }
  func set(_ path: String, _ data: [UInt8]) { lock.withLock { items[path] = .some(data) } }
  var paths: [String] { lock.withLock { Array(items.keys) } }

  private func parent(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
    return String(path[..<slash])
  }

  func read(_ path: String) throws -> [UInt8] {
    switch self[path] {
    case .some(.some(let data)): return data
    case .some(.none): throw BackendError.isDirectory
    case .none: throw BackendError.notFound
    }
  }
  func write(_ path: String, _ data: [UInt8]) throws { set(path, data) }
  func list(_ path: String) throws -> [BackendEntry] {
    lock.withLock {
      items.filter { $0.key != "/" && parent($0.key) == path }.map { key, value in
        BackendEntry(
          name: String(key[key.index(after: key.lastIndex(of: "/")!)...]),
          kind: value == nil ? .directory : .file)
      }
    }
  }
  func stat(_ path: String) throws -> BackendStat {
    if path == "/" { return BackendStat(kind: .directory) }
    switch self[path] {
    case .some(.some(let data)): return BackendStat(kind: .file, size: UInt64(data.count))
    case .some(.none): return BackendStat(kind: .directory)
    case .none: throw BackendError.notFound
    }
  }
  func mkdir(_ path: String) throws { lock.withLock { items[path] = .some(nil) } }
  func remove(_ path: String) throws { _ = lock.withLock { items.removeValue(forKey: path) } }
  func rename(_ path: String, to target: String) throws {
    lock.withLock {
      for key in items.keys where key == path || key.hasPrefix(path + "/") {
        items[target + key.dropFirst(path.count)] = items.removeValue(forKey: key)!
      }
    }
  }
}

@Test func aBackendReplacesThePrivateTree() async throws {
  let memory = MemoryBackend()
  await #expect(throws: HostError.unsupported) {
    try await Sandbox.create(Create(store: try Store.memory(), tools: [fs(backend: memory)]))
  }
  await #expect(throws: HostError.unsupported) { try await Sandbox.create(Create(tools: [fs(root: "/project")])) }
  let owner = try await Sandbox.create(
    Create(tools: [javascript(), fs(backend: memory)], files: [("/work/seed", Array("21".utf8))]))
  #expect(memory["/seed"] == .some(Array("21".utf8)))
  let run = try await owner.js.exec(
    """
    await tools.fs.mkdir('src/docs', { recursive: true })
    const seed = await tools.fs.readFile('seed', 'utf8')
    await tools.fs.writeFile('src/a', String(2 * Number(seed)))
    await tools.fs.rename('src/a', 'src/b')
    text(JSON.stringify(await tools.fs.readdir('src', { withFileTypes: true })))
    """)
  #expect(run.output == [.text(#"[{"name":"b","type":"file"},{"name":"docs","type":"directory"}]"#)])
  // The guest's writes live in the backend under paths relative to /work.
  #expect(memory["/src/b"] == .some(Array("42".utf8)))
  #expect(memory["/src/docs"] == .some(nil))
  #expect(memory.paths.allSatisfy { !$0.hasPrefix("/work") })
  // A write the storage makes outside the sandbox reaches the next read.
  memory.set("/seed", Array("outside".utf8))
  #expect(try await owner.fs.readFile("seed", encoding: "utf8") == "outside")
  await #expect(throws: HostError.notFound) { try await owner.fs.readFile("missing") }
  let moved = MemoryBackend()
  let repo = try await Sandbox.create(Create(tools: [javascript(), fs(root: "/project", backend: moved)]))
  #expect(try repo.capabilities().cwd == "/project")
  try await repo.fs.writeFile("/project/out", "ok")
  #expect(moved["/out"] == .some(Array("ok".utf8)))
}

@Test func imagesValidateWhatTheyBuild() async throws {
  let image = try Images.build(["globalThis.rate = 21"], memoryBytes: 8 << 20)
  try Images.validate(image)
  var damaged = image
  damaged[damaged.count / 2] ^= 0xff
  #expect(throws: HostError.invalidImage) { try Images.validate(damaged) }
  #expect(throws: HostError.invalidImage) { try Images.validate(Array(image.prefix(64))) }
  #expect(throws: HostError.limit) { try Images.build([], memoryBytes: 1 << 20) }
  let sandbox = try await Sandbox.create(Create(tools: [javascript(JavaScriptOptions(image: image))]))
  #expect(try await sandbox.js.exec("text(2 * rate)").output == [.text("42")])
}

@Test func sessionsAndCellsStartFromAStoredSeed() async throws {
  let sandbox = try await Sandbox.create()
  let session = try sandbox.js.session.create(
    SessionOptions(stored: ["currency": "EUR", "invoices": 41], maxChecks: 50))
  let turn = try await session.exec("store('invoices', load('invoices') + 1); text(load('currency'))")
  #expect(turn.output == [.text("EUR")])
  #expect(turn.stored == ["invoices": 42])
  // The session's ceiling bounds every turn.
  await #expect(throws: RunError.self) { try await session.exec("for (;;) {}") }
  let cell = try sandbox.js.spawn("text(String(load('n') * 2))", SpawnOptions(stored: ["n": 21]))
  while try await cell.next() != nil {}
  guard case .success(let run) = cell.result() else { throw HostError.unsupported }
  #expect(run.output == [.text("42")])
  // A write past the room fails the run.
  let tight = try sandbox.js.spawn("store('big', 'x'.repeat(4096))", SpawnOptions(storageBytes: 1024))
  while try await tight.next() != nil {}
  guard case .failure = tight.result() else { throw HostError.unsupported }
}

@Test func filesReturnCommitsRangesTypesAndCopies() async throws {
  let sandbox = try await Sandbox.createLite(Create(tools: [fs()], files: [("/work/a.txt", Array("0123456789".utf8))]))
  #expect(try await sandbox.fs.readFile("a.txt", offset: 2, length: 3) == Array("234".utf8))
  guard case .committed(let paths, let version) = try await sandbox.fs.writeFile("b.txt", "B") else {
    throw HostError.unsupported
  }
  #expect(paths == ["/work/b.txt"])
  #expect(try await sandbox.fs.writeFile("b.txt", "C", mode: .create) == .conflict)
  let appended = try await sandbox.fs.appendFile("b.txt", "D")
  guard case .committed(_, let after) = appended else { throw HostError.unsupported }
  #expect(after.revision > version.revision)
  #expect(after.incarnation == version.incarnation)
  #expect("\(appended)" == "committed")
  try await sandbox.fs.mkdir("dir/sub", recursive: true)
  try await sandbox.fs.cp("dir", to: "copy", recursive: true)
  #expect(try await sandbox.fs.readdirWithFileTypes("copy") == [Dirent(name: "sub", type: .directory)])
  await #expect(throws: HostError.exists) { try await sandbox.fs.copyFile("a.txt", to: "b.txt", exclusive: true) }
  try await sandbox.fs.rmdir("copy", recursive: true)
  await #expect(throws: HostError.notFound) { try await sandbox.fs.stat("copy") }
  // An observation survives a round trip through its Codable form.
  let window = try await sandbox.fs.readText("b.txt")
  let saved = try JSONEncoder().encode(window.file)
  let restored = try JSONDecoder().decode(Observation.self, from: saved)
  #expect(restored == window.file)
  #expect(try await sandbox.fs.edit(restored, oldText: "BD", newText: "ok").isCommitted)
  #expect(try await sandbox.fs.writeText(restored, "stale") == .conflict)
}

struct Quote: Decodable, Sendable { let units: Int }

@Test func actionsDecodeTheirInputAndInstallationChecksTools() async throws {
  let sandbox = try await Sandbox.create(
    Create(tools: [
      javascript(),
      tool("market").action("price", schema: #"{"type":"object"}"#) { (_, quote: Quote) in
        .number(Double(quote.units * 21))
      },
    ]))
  #expect(try await sandbox.invoke("market.price", ["units": 2]) == 42)
  await #expect(throws: HostError.self) { try await sandbox.invoke("market.price", ["units": "two"]) }
  let rejected = try await sandbox.js.exec(
    "text(await tools.market.price({ units: 'two' }).catch((e) => e.message.split(':')[0]))")
  #expect(rejected.output == [.text("Invalid input")])
  #expect(sandbox.id == nil)
  let stored = try await Sandbox.create(Create(store: try Store.memory(), id: "job"))
  #expect(stored.id == "job")
  await #expect(throws: HostError.unsupported) { try await Sandbox.create(Create(tools: [tool("empty")])) }
  await #expect(throws: HostError.unsupported) {
    try await Sandbox.create(Create(tools: [tool("bad").action("a", schema: "{") { _, _ in .null }]))
  }
  await #expect(throws: HostError.unsupported) {
    try await Sandbox.create(
      Create(tools: [tool("mixed").action("a") { _, _ in .null }.syncAction("b") { _ in .null }]))
  }
  #expect(Library.esnext.linked)
}

@Test func aCellKeepsTheStateNextReturnedAndRefusesABusySnapshot() async throws {
  let gate = Counter()
  let sandbox = try await Sandbox.create(
    Create(tools: [
      javascript(),
      tool("slow").action("get") { _, _ in
        gate.add()
        try await Task.sleep(for: .milliseconds(200))
        return 9
      },
    ]))
  let cell = try sandbox.js.spawn("text('a'); const n = await tools.slow.get(); text(String(n)); await tools.host()")
  async let step = cell.next()
  while gate.value == 0 { try await Task.sleep(for: .milliseconds(5)) }
  #expect(throws: HostError.busy) { try cell.snapshot() }
  let state = try await step
  #expect(state?.pending.count == 1)
  #expect(cell.state == state)
  _ = try cell.snapshot()
  let session = try sandbox.js.session.create()
  let seen = Recorder()
  let subscription = session.on(.all) { seen.add($0) }
  _ = try await session.exec("text('x'); console.log('y')")
  #expect(seen.events.count == 2)
  _ = subscription
}

@Test func jsonKeepsKeyOrderAndJavaScriptNumbers() async throws {
  // Unsorted keys and an exponent catch a sorted writer and Swift's `1e-07`.
  let sandbox = try await Sandbox.create()
  let cell = try sandbox.js.spawn(
    "const v = await tools.lookup({z: 1, a: 2}); text(JSON.stringify(v))",
    SpawnOptions(deterministic: Deterministic(seed: 1, startedAt: 1_797_292_800_000)))
  guard case .tool(let id, "lookup", let input, _, _)? = cell.state.pending.first else {
    Issue.record("expected the lookup call")
    return
  }
  #expect(input.text == #"{"z":1,"a":2}"#)
  let state = try cell.resolve(id, try #require(Json(parsing: #"{"b":1,"a":0.0000001}"#)))
  #expect(state.events.last == .output(.text(#"{"b":1,"a":1e-7}"#)))
  let answer = try #require(try cell.takeAnswers().first { if case .tool = $0.call { true } else { false } })
  #expect(answer.value?.text == #"{"b":1,"a":1e-7}"#)
  #expect(answer.json.text.hasPrefix(#"{"call":{"type":"tool","id":1,"name":"lookup","input":{"z":1,"a":2}}"#))

  // Number::toString from ECMA-262, written by hand: each form and both sides of its bounds.
  let numbers = "[1e21,1e20,5e-324,-0,0.000001,1.5e-7,123.456,-1e-7,0.1,1.7976931348623157e308]"
  let written = "[1e+21,100000000000000000000,5e-324,0,0.000001,1.5e-7,123.456,-1e-7,0.1,1.7976931348623157e+308]"
  #expect(try #require(Json(parsing: numbers)).text == written)
  #expect(Json(parsing: #"{"a":1,"b":2,"a":3}"#)?.text == #"{"a":3,"b":2}"#)
  #expect(Json(parsing: #""\b\f\u0001\ud83d\ude00""#)?.text == "\"\\b\\f\\u0001\u{1F600}\"")
  #expect(Json(parsing: "01") == nil)
  #expect(Json(parsing: "[1,]") == nil)
}

@Test func spawnSeedsStoredValuesAndBoundsNewWrites() async throws {
  // `z` before `y` catches a sorted `stored`, and 100 bytes cross the 64-byte room.
  let sandbox = try await Sandbox.create()
  let cell = try sandbox.js.spawn(
    "store('z', load('b')); store('y', load('a')); text(JSON.stringify([load('b'), load('a')]))",
    SpawnOptions(stored: ["b": 1, "a": 2], storageBytes: 64))
  #expect(try await cell.next() == nil)
  let run = try #require(try cell.result()?.get())
  #expect(run.output == [.text("[1,2]")])
  #expect(Array(run.stored.keys) == ["z", "y"])
  #expect(Json.object(run.stored).text == #"{"z":1,"y":2}"#)

  let full = try sandbox.js.spawn("store('k', 'x'.repeat(100))", SpawnOptions(storageBytes: 64))
  #expect(try await full.next() == nil)
  guard case .failure(.failed)? = full.result() else {
    Issue.record("expected the store to fail")
    return
  }
}

@Test func pythonYieldsAMissingModuleAndRunsADeclinedScript() async throws {
  // The parity suite resolves `py.command`. Here the request names its modules, and a declined
  // call runs the script in the cell, whose write before the import then lands.
  let sandbox = try await Sandbox.create(Create(tools: [fs(), python()]))
  let source = "open('log', 'w').write('ran')\nimport numpy as np\nprint(np.ones(2))"
  let cell = try sandbox.py.spawn(source)
  guard case .tool(let id, "py.command", let input, _, _)? = try await cell.next()?.pending.first else {
    Issue.record("expected the py.command call")
    return
  }
  let expected: Json = ["source": .string(source), "argv": [], "stdin": "", "cwd": "/work", "modules": ["numpy"]]
  #expect(input == expected)
  _ = try cell.reject(id, "no hand")
  #expect(try await cell.next() == nil)
  let value = try #require(try cell.result()?.get().value)
  #expect(value["stderr"]?.string?.hasSuffix("ModuleNotFoundError: No module named 'numpy'\n") == true)
  #expect(try await sandbox.fs.readFile("log", encoding: "utf8") == "ran")
}
