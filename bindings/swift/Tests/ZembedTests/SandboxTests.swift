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
  let sandbox = try Sandbox.create()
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
  let sandbox = try Sandbox.with(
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
  #expect(throws: HostError.closed) { try sandbox.fs.readdir(".") }
}

@Test func cancellingTheTaskCancelsTheRun() async throws {
  let sandbox = try Sandbox.create()
  let run = Task { try await sandbox.js.exec("await new Promise(r => setTimeout(r, 60000))") }
  try await Task.sleep(nanoseconds: 50_000_000)
  run.cancel()
  await #expect(throws: RunError.cancelled) { try await run.value }
  // The sandbox stays usable after a cancelled run.
  #expect(try await sandbox.js.exec("1 + 1").value == 2)
}

@Test func anActionReadsFilesThroughItsInvocationView() async throws {
  let sandbox = try Sandbox.create(
    Create(
      tools: [
        javascript(),
        tool("ledger").action("total") { invocation, input in
          #expect(invocation.name == "ledger.total")
          #expect(input == ["file": "prices.txt"])
          let text = try invocation.sandbox.fs.readFile("prices.txt", encoding: "utf8")
          return .number(text.split(separator: ",").compactMap { Double($0) }.reduce(0, +))
        },
      ],
      files: [("/work/prices.txt", Array("20,22".utf8))]))
  let run = try await sandbox.js.exec("await tools.ledger.total({ file: 'prices.txt' })")
  #expect(run.value == 42)
}

@Test func actionErrorsRejectTheGuestPromise() async throws {
  let sandbox = try Sandbox.with(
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
  let sandbox = try Sandbox.create(Create(fuel: 1_000_000))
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
  let sandbox = try Sandbox.create()
  let view = try sandbox.scope(Scope(tools: ["js"]))
  let sibling = try sandbox.scope(Scope())
  view.revoke()
  await #expect(throws: HostError.closed) { try await view.js.exec("1") }
  #expect(try await sibling.js.exec("2").value == 2)
  // A view without fs cannot read files, and the owner still can.
  #expect(throws: HostError.denied) { try sibling.scope(Scope(tools: ["js"])).fs.readdir(".") }
  #expect(try sandbox.fs.readdir(".") == [])
}

@Test func manualTimersStayPendingForTheHost() async throws {
  let sandbox = try Sandbox.create()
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
  let first = try Sandbox.create(Create(store: store, tools: [javascript(), fs()]))
  try first.fs.writeFile("notes.txt", "kept")
  first.close()
  let second = try Sandbox.restore(Create(store: store, tools: [javascript(), fs()]))
  #expect(try second.fs.readFile("notes.txt", encoding: "utf8") == "kept")
  let other = try Sandbox.create(Create(store: store, id: "other", tools: [javascript(), fs()]))
  #expect(throws: (any Error).self) { try other.fs.readFile("notes.txt", encoding: "utf8") }
}

@Test func fileBytesCrossTheCoreRaw() async throws {
  let sandbox = try Sandbox.createLite(Create(tools: [fs()]))
  // Invalid UTF-8 and every byte value survive a write, an append and a read.
  let bytes: [UInt8] = Array(0...255) + [0xff, 0xfe]
  try sandbox.fs.writeFile("blob", bytes: bytes)
  try sandbox.fs.appendFile("blob", bytes: [0xc3])
  #expect(try sandbox.fs.readFile("blob") == bytes + [0xc3])
  #expect(try sandbox.fs.stat("blob").size == 259)
}

@Test func capabilitiesReportTheViewsGrants() async throws {
  let sandbox = try Sandbox.create(
    Create(tools: [javascript(), tool("ledger").action("total") { _, _ in .null }], fuel: 1_000_000))
  let view = try sandbox.scope(Scope(tools: ["ledger"], fuel: 5_000))
  let owner = try sandbox.capabilities()
  #expect(owner.fuel == 1_000_000)
  #expect(owner.tools == ["ledger"])
  let narrowed = try view.capabilities()
  #expect(narrowed.fuel == 5_000)
  #expect(narrowed.tools == ["ledger"])
}

@Test func invokeRunsAnActionThroughItsInvocationView() async throws {
  let sandbox = try Sandbox.with(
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
  let first = try Sandbox.create(options)
  #expect(try await run(first, "job-1") == [.text("Tool failed")])
  #expect(try first.net.uncertain() == [])
  let second = try Sandbox.restore(options)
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
  let first = try Sandbox.create(Create(store: try Store.sqlite(path: path, key: key), tools: [fs()]))
  try first.fs.writeFile("notes.txt", "kept")
  first.close()
  // A second store on the same file stands for a new process.
  let second = try Sandbox.restore(Create(store: try Store.sqlite(path: path, key: key), tools: [fs()]))
  #expect(try second.fs.readFile("notes.txt", encoding: "utf8") == "kept")
  second.close()
  let wrong = [UInt8](repeating: 8, count: 32)
  #expect(throws: HostError.corrupt) {
    try Sandbox.restore(Create(store: try Store.sqlite(path: path, key: wrong), tools: [fs()]))
  }
  #expect(throws: HostError.invalidJson) { try Store.sqlite(path: path, key: [1]) }
}

@Test func jsonKeepsKeyOrderAndJavaScriptNumbers() throws {
  // Unsorted keys and an exponent catch a sorted writer and Swift's `1e-07`.
  let sandbox = try Sandbox.create()
  let cell = try sandbox.js.spawn(
    "const v = await tools.lookup({z: 1, a: 2}); text(JSON.stringify(v))",
    SpawnOptions(deterministic: Deterministic(seed: 1, startedAt: 1_797_292_800_000)))
  guard case .tool(let id, "lookup", let input, _)? = cell.state.pending.first else {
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
  let sandbox = try Sandbox.create()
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
