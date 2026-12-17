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
