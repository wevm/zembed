// Exchange checkpoints with the other SDKs through tests/sdk/parity.ts, in the modes of the
// Rust and Zig workers.
import Foundation
import Zembed

// Collects a line from event hooks, which run on the driver's task.
final class Line: @unchecked Sendable {
  private let lock = NSLock()
  private var text = ""
  func add(_ part: String) { lock.withLock { text += part } }
  var value: String { lock.withLock { text } }
}

struct ParityError: Error, CustomStringConvertible {
  var description: String
  init(_ description: String) { self.description = description }
}

func write(_ text: String) {
  FileHandle.standardOutput.write(Data(text.utf8))
}

func write(_ bytes: [UInt8]) {
  FileHandle.standardOutput.write(Data(bytes))
}

func describe(_ state: State) -> String {
  var line = "\(state.status.rawValue)[" + state.pending.map { "\($0.id)," }.joined() + "]"
  for event in state.events {
    switch event {
    case .call(.tool(let id, let name, let input, _, _)): line += "\(name):\(id):\(input.text)|"
    case .call(.timer(let id, let delay)): line += "setTimeout:\(id):\(delay)|"
    case .call(.clock): line += "clock|"
    case .output(.text(let text)): line += "text:\(text)|"
    case .output(.audio(let dataUrl)): line += "audio:\(dataUrl)|"
    case .output(.image): line += "image|"
    case .store(let key, let value): line += "\(key)=\(value.text)|"
    case .timerCleared(let id): line += "clear:\(id)|"
    case .message(let name, let data): line += "message:\(name):\(data.text)|"
    case .log(let log): line += "log:\(log.level.rawValue):\(log.text)|"
    case .notice(let text): line += "notice:\(text)|"
    case .yield: line += "yield|"
    }
  }
  if let value = state.value { line += "value:\(value.text)|" }
  return line
}

func firstText(_ output: [Output]) throws -> String {
  guard case .text(let text)? = output.first else { throw ParityError("expected a successful text result") }
  return text
}

func stdin() -> [UInt8] {
  Array(FileHandle.standardInput.readDataToEndOfFile())
}

func env(_ name: String) -> String? {
  ProcessInfo.processInfo.environment[name]
}

func seeded() throws -> Deterministic? {
  guard let value = env("ZEMBED_DETERMINISTIC") else { return nil }
  let parts = value.split(separator: ":")
  guard parts.count == 2, let seed = UInt64(parts[0]), let started = Double(parts[1]) else {
    throw ParityError("bad seed")
  }
  return Deterministic(seed: seed, startedAt: started)
}

// Report whether the linked image holds every named library, then run one check of it.
func library(_ names: [String]) async throws {
  let lib = try names.map { name in
    guard let entry = Library(rawValue: name) else { throw ParityError("unknown library") }
    return entry
  }
  let runtime: Runtime
  do {
    runtime = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(lib: lib))]))
  } catch HostError.unsupported {
    return write("unsupported")
  }
  write(try firstText(try await runtime.js.exec("text(typeof Intl)").output))
}

// Write the image of the setup scripts, or the build error and its message.
func buildImage(_ scripts: [String]) throws {
  do {
    write(try Images.build(scripts))
  } catch HostError.imageSetup(let text) {
    write(text)
  }
}

// Run one fresh source on the image from stdin, or report that create refused the image.
func runImage(_ source: String) async throws {
  let runtime: Runtime
  do {
    runtime = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(image: stdin()))]))
  } catch HostError.invalidImage {
    return write("invalid")
  }
  write(try firstText(try await runtime.js.exec(source).output))
}

// Create a runtime with the locale files ZEMBED_LOCALES names as `tag=path` pairs, or with the
// built-in locales when it reads `builtin`. Without input, snapshot a cell waiting on a call and
// print `ok`, a line feed and the snapshot. With input, restore it and print `ok` or
// `stale-snapshot:` and the refusal. A refused file prints `invalid-locale`.
func locales() async throws {
  let pairs = env("ZEMBED_LOCALES") ?? ""
  var files: [String: [UInt8]] = [:]
  for pair in pairs.split(separator: ",") where pairs != "builtin" {
    guard let at = pair.firstIndex(of: "=") else { throw ParityError("expected tag=path") }
    let path = String(pair[pair.index(after: at)...])
    files[String(pair[..<at])] = Array(try Data(contentsOf: URL(fileURLWithPath: path)))
  }
  let chosen = pairs == "builtin" ? Locales.builtin : Locales(files)
  let input = stdin()
  let runtime: Runtime
  do {
    runtime = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(locales: chosen))]))
  } catch HostError.invalidLocale {
    return write("invalid-locale")
  }
  if input.isEmpty {
    let cell = try runtime.js.spawn("text(await tools.a(1))")
    write("ok\n")
    return write(try cell.snapshot())
  }
  do {
    _ = try runtime.js.restore(input)
    write("ok")
  } catch HostError.staleSnapshot(let refusal) {
    write("stale-snapshot:\(refusal)")
  }
}

// A fresh run, a manual cell and a session turn read the same fixed sources.
func sources(_ source: String) async throws {
  let runtime = try await Runtime.create(
    Create(
      tools: [javascript()], clock: Clock(wall: { 1234 }, monotonic: { 17 }),
      random: Random(number: { 0.25 }) { bytes in
        for index in bytes.indices { bytes[index] = 9 }
        return true
      }))
  let fresh = try await runtime.js.exec(source)
  guard case .output(let manual)? = try runtime.js.spawn(source).state.events.first else {
    throw ParityError("expected manual output")
  }
  let turn = try await runtime.js.session.create().exec(source)
  write([try firstText(fresh.output), try firstText([manual]), try firstText(turn.output)].joined(separator: "|"))
}

// A fresh run takes context and bytes and reports its messages through the hook.
func fresh(_ runtime: Runtime, _ source: String) async throws {
  let line = Line()
  let run = try await runtime.js.exec(
    source,
    Exec(context: ["n": 21], bytes: ["input": [1, 2, 3]]) { event in
      if case .message(let name, let data) = event { line.add("message:\(name):\(data.text)|") }
    })
  for item in run.output {
    guard case .text(let text) = item else { throw ParityError("expected text") }
    line.add("text:\(text)")
  }
  write(line.value)
}

func manual(_ language: String, _ source: String, _ saved: [UInt8]) async throws {
  let runtime = try await Runtime.create(Create(tools: [javascript(), fs(), sh(), python()]))
  let cell: Cell
  switch language {
  case "js": cell = try saved.isEmpty ? runtime.js.spawn(source) : runtime.js.restore(checkpoint: saved)
  case "sh": cell = try saved.isEmpty ? runtime.sh.spawn(source) : runtime.sh.restore(checkpoint: saved)
  case "py": cell = try saved.isEmpty ? runtime.py.spawn(source) : runtime.py.restore(checkpoint: saved)
  default: throw ParityError("unknown language")
  }
  guard let wait = try await cell.next(), wait.pending.count == 1,
    case .tool(let id, let name, _, _, _) = wait.pending[0] else { throw ParityError("expected one tool") }
  if saved.isEmpty {
    write(name + "\n")
    return write(try cell.checkpoint())
  }
  guard wait.events.isEmpty else { throw ParityError("repeated events") }
  do {
    try cell.reject(id + 1, "late")
    throw ParityError("accepted a reply for another call")
  } catch HostError.unknownCall {}
  try cell.resolve(id, name.hasSuffix(".command") ? ["status": 1, "stderr": "late\n"] : "7")
  guard try await cell.next() == nil, let value = try cell.result()?.get().value else {
    throw ParityError("expected a result")
  }
  write(value.text)
}

// Restore another release's checkpoint and print the reason the SDK names for its refusal.
func incompatible(_ language: String, _ saved: [UInt8]) async throws {
  let runtime = try await Runtime.create(Create(tools: [javascript(), sh()]))
  do {
    _ = try language == "sh" ? runtime.sh.restore(checkpoint: saved) : runtime.js.restore(checkpoint: saved)
    write("resumed")
  } catch HostError.incompatible(let reason) {
    switch reason {
    case .format: write("format")
    case .specVersion: write("spec-version")
    case .fingerprint: write("fingerprint")
    }
  }
}

// Start a cell with `next` and checkpoint it, or restore one and answer each pass with 42.
func looped(_ runtime: Runtime, _ source: String, _ input: [UInt8]) async throws {
  let cell = try input.isEmpty ? runtime.js.spawn(source) : runtime.js.restore(
    checkpoint: input, replies: [.reject(3, "late"), .resolve(2, 42)])
  while let state = try await cell.next() {
    write(describe(state))
    guard let call = state.pending.first else { throw ParityError("no call") }
    if input.isEmpty {
      write("\n")
      return write(try cell.checkpoint())
    }
    try cell.resolve(call.id, 42)
  }
  guard let result = cell.result() else { throw ParityError("no result") }
  var line = "result:"
  for item in try result.get().output {
    guard case .text(let text) = item else { throw ParityError("expected text") }
    line += "text:\(text)|"
  }
  write(line + "\n")
}

// Replay the TypeScript answers in stdin, settle each remaining call with 42, then print the
// answers the replayed cell recorded in their JSON form.
func replayed(_ runtime: Runtime, _ source: String, _ input: [UInt8]) throws {
  guard let answers = Json(parsing: Data(input))?.array else { throw ParityError("bad answers") }
  let cell = try runtime.js.spawn(
    source,
    SpawnOptions(deterministic: try seeded(), answers: try answers.map(Answer.init(json:)), id: "replay-1"))
  var line = describe(cell.state)
  for _ in 0..<64 {
    guard let call = cell.state.pending.last else { break }
    line += describe(try cell.resolve(call.id, 42))
  }
  write(line + "\n" + Json.array(try cell.takeAnswers().map(\.json)).text + "\n")
}

func admission(_ runtime: Runtime, _ source: String, _ script: String) async throws {
  let session = try runtime.js.session.create()
  do {
    _ = try await session.exec(source, TurnOptions(tools: []))
    throw ParityError("expected a denied turn")
  } catch HostError.denied {}
  let allowed = try await session.exec(source, TurnOptions(tools: ["js"]))
  guard allowed.output == [.text("42")] else { throw ParityError("expected 42") }
  // A failed turn still reports the writes the session keeps.
  do {
    _ = try await session.exec("store('checkpoint', 42); throw new Error('oops')")
    throw ParityError("expected a failed turn")
  } catch RunError.failed(_, _, _, let stored) {
    guard stored == ["checkpoint": 42] else { throw ParityError("expected the stored write") }
  }
  guard try await session.exec("text(load('checkpoint'))").output == [.text("42")] else {
    throw ParityError("expected the kept write")
  }
  do {
    _ = try await runtime.js.exec(script)
    throw ParityError("expected an operations limit")
  } catch RunError.limited(let limit, let output, let logs, let stored) {
    guard limit == .operations, output == [.text("before")], logs.isEmpty, stored.isEmpty else {
      throw ParityError("unexpected limit \(limit) \(output)")
    }
  }
  guard try await runtime.fs.writeText("partial", "ok").isCommitted else { throw ParityError("expected a commit") }
}

// The shared declaration case of tests/sdk/parity.ts: two custom tools and a network grant.
func declarations() async throws {
  let runtime = try await Runtime.createLite(
    Create(
      tools: [
        network { _ in throw ToolError("Unreachable") },
        tool("market")
          .action(
            "quote", description: "Returns the price of `units` units.\nRounds to cents.",
            schema: """
              {"type":"object","properties":{
                "units":{"type":"integer","description":"How many"},
                "side":{"enum":["buy","sell"]}
              },"required":["units"]}
              """
          ) { _, _ in nil }
          .action("ping") { _, _ in nil },
        tool("music").syncAction(
          "track", description: "Plays */ now",
          schema: ##"{"$ref":"#/$defs/Label","enum":["A"],"$defs":{"Label":{"type":"string"}}}"##
        ) { _ in nil },
        search(),
      ],
      permissions: Permissions(net: ["api.example.org"])))
  write(try runtime.declarations())
}

// One tool and one site that JavaScript, Python and the shell reach. Prints a cell's first text,
// or a script's `code|stdout|stderr`.
func shared(_ language: String, _ source: String) async throws {
  let runtime = try await Runtime.create(
    Create(
      tools: [
        javascript(), fs(), sh(), python(),
        network { request in
          request.url.hasSuffix("/hop")
            ? Response(status: 307, location: "/price")
            : Response(status: 200, body: Array("21".utf8))
        },
        tool("market").action("echo") { _, input in
          if input.string == "no" { throw ToolError("Refused") }
          return input
        },
      ],
      permissions: Permissions(net: ["api.example.org"])))
  if language == "js" {
    return write(try firstText(try await runtime.js.exec(source).output))
  }
  if language == "sh" {
    let run = try await runtime.sh.exec(source)
    return write("\(run.exitCode)|\(run.stdout)|\(run.stderr)")
  }
  let run = try await runtime.py.exec(source)
  write("\(run.exitCode)|\(run.stdout)|\(run.stderr)")
}

// Leaves `grep` to the host, answers it once and prints `argv stdin|stdout`.
func hostCommands(_ source: String) async throws {
  let runtime = try await Runtime.create(Create(tools: [sh()]))
  let cell = try runtime.sh.spawn(source, ScriptOptions(hostCommands: ["grep"]))
  guard let wait = try await cell.next(), case .tool(let id, _, let input, _, _) = wait.pending.first,
    let argv = input["argv"], let stdin = input["stdin"]?.string
  else { throw ParityError("expected one tool") }
  _ = try cell.resolve(id, ["status": 0, "stdout": "p\nq\n"])
  guard try await cell.next() == nil, let value = try cell.result()?.get().value,
    let stdout = value["stdout"]?.string
  else { throw ParityError("expected a result") }
  write("\(argv.text) \(stdin)|\(stdout)")
}

// The shared inspection case of tests/sdk/parity.ts: a file, a tool and a network grant.
func inspect(_ source: String) async throws {
  let runtime = try await Runtime.create(
    Create(
      tools: [
        fs(), sh(), python(), network { _ in throw ToolError("Unreachable") },
        tool("market").action("quote") { _, _ in nil },
      ],
      files: [("/work/a.txt", Array("beta\n".utf8))],
      permissions: Permissions(net: ["api.example.org"])))
  // Spawn's verdicts, exec's, then spawn's with two commands left to the host.
  let spawned = summary(try runtime.sh.inspect(source))
  let executed = summary(try runtime.sh.inspect(source, exec: true))
  let listed = summary(try runtime.sh.inspect(source, hostCommands: ["grep", "python3"]))
  write("\(spawned)\n\(executed)\n\(listed)")
}

func summary(_ report: Inspection) -> String {
  var line = "\(report.complete) \(report.runnable)"
  for c in report.commands {
    let options = c.options.map { "\($0)" } ?? "-"
    let paths = c.paths.map { "\($0.access):\($0.path)=\($0.allowed.map { "\($0)" } ?? "null")" }
    let urls = c.urls.map { "\($0.url)=\($0.allowed)" }
    line += ";\(c.line) \(c.name ?? "-") \(c.kind.rawValue) \(c.reason?.rawValue ?? "-") \(options)"
    line += " [\(paths.joined(separator: ","))] [\(urls.joined(separator: ","))]"
  }
  return line
}

func session(_ runtime: Runtime, _ source: String, _ slice: UInt64, _ next: String, _ input: [UInt8]) throws {
  let session = try input.isEmpty ? runtime.js.session.create() : runtime.js.session.restore(input)
  let turn = try session.spawn(
    input.isEmpty ? source : next, TurnOptions(typescript: input.isEmpty, slice: slice))
  write(describe(turn.state) + "\n")
  if input.isEmpty { write(try session.snapshot()) }
}

func cell(_ runtime: Runtime, _ source: String, _ slice: UInt64, _ input: [UInt8]) throws {
  if input.isEmpty {
    var options = SpawnOptions(slice: slice)
    if let context = env("ZEMBED_CONTEXT") { options.context = Json(parsing: context) }
    options.deterministic = try seeded()
    // Comma-separated `name:hex` pairs become the cell's byte handles.
    for pair in (env("ZEMBED_BYTES") ?? "").split(separator: ",") {
      let parts = pair.split(separator: ":", omittingEmptySubsequences: false)
      guard parts.count == 2 else { throw ParityError("bad handle") }
      let hex = Array(parts[1])
      options.bytes[String(parts[0])] = try stride(from: 0, to: hex.count, by: 2).map { index in
        guard index + 1 < hex.count, let byte = UInt8(String(hex[index...index + 1]), radix: 16) else {
          throw ParityError("bad hex")
        }
        return byte
      }
    }
    let cell = try runtime.js.spawn(source, options)
    write(describe(cell.state) + "\n")
    return write(try cell.snapshot())
  }
  let cell = try runtime.js.restore(input)
  // A deterministic scenario settles each call at this time.
  let now = env("ZEMBED_NOW").flatMap(Double.init)
  var line = describe(cell.state)
  for _ in 0..<1024 {
    let state: State
    switch cell.state.status {
    case .paused: state = try cell.proceed()
    case .waiting:
      guard let call = cell.state.pending.last else { throw ParityError("no call") }
      state = call.id == 2 ? try cell.reject(2, "denied") : try cell.resolve(call.id, 42, now: now)
    default: return write(line + "\n")
    }
    if state.status != .paused { line += describe(state) }
  }
  throw ParityError("too many steps")
}

// The core-owned rules case of tests/sdk/parity.ts, as the Rust worker writes it.
func rules() async throws {
  let runtime = try await Runtime.create(
    Create(tools: [javascript(), tool("t").action("a") { _, _ in throw ToolError("Limit") }]))
  var line = ""
  do {
    _ = try await runtime.invoke("t.a")
    line += "message:none|"
  } catch HostError.action(let message) {
    line += "message:action:\(message)|"
  }
  let cell = try runtime.js.spawn("text(1)")
  while try await cell.next() != nil {}
  line += "result:"
  for _ in 0..<2 {
    guard case .success(let run)? = cell.result() else { throw ParityError("no result") }
    line += try firstText(run.output) + ","
  }
  let stored = try await Runtime.create(Create(store: try Store.memory()))
  line += "|id:\(stored.id ?? "none")|"
  do {
    _ = try await Runtime.create(
      Create(tools: [
        tool("m").action("a") { _, _ in .null }.syncAction("b") { _ in .null }
      ]))
    line += "mixed:created|"
  } catch HostError.unsupported {
    line += "mixed:unsupported|"
  }
  let all: [Library] = [.esnext, .esnextIntl, .esnextTemporal, .node, .web]
  line += "libraries:" + all.filter(\.linked).map(\.rawValue).joined(separator: ",")
  write(line)
}

// The core's text for a failed call, as tests/sdk/parity.ts checks it. A thrown error that is
// not a `ToolError` is a failure without a message.
func failedCalls() async throws {
  let runtime = try await Runtime.create(
    Create(tools: [
      javascript(),
      tool("t")
        .action("fail") { _, _ in throw ParityError("private") }
        .action("late") { _, _ in throw ToolError("late") },
    ]))
  let run = try await runtime.js.exec(
    "text([await tools.t.fail().catch((e) => e.message), await tools.t.late().catch((e) => e.message)])")
  write("failed:\(try firstText(run.output))|")
}

// A cell limit outside 0 to 2^32 - 1, which the core refuses, as tests/sdk/parity.ts checks.
func cellLimits() async throws {
  let runtime = try await Runtime.create(Create(tools: [javascript()]))
  let attempt = { (slice: UInt64) -> String in
    do {
      _ = try runtime.js.spawn("text(1)", SpawnOptions(slice: slice))
      return "ok"
    } catch HostError.limit {
      return "limit"
    } catch {
      return "other"
    }
  }
  write("limits:\(attempt(1 << 32)),\(attempt((1 << 32) - 1))|")
}

// A call from inside a host callback reaches the core, which refuses it as busy.
func reentrant() async throws {
  final class Holder: @unchecked Sendable {
    let lock = NSLock()
    var runtime: Runtime?
    var seen: String?
  }
  let holder = Holder()
  let runtime = try await Runtime.create(
    Create(
      tools: [javascript()],
      clock: Clock(
        wall: {
          if let runtime = holder.lock.withLock({ holder.runtime }) {
            var named = "ok"
            do {
              _ = try runtime.js.spawn("text(1)")
            } catch {
              named = String("\(error)".prefix { $0 != "(" })
            }
            holder.lock.withLock { holder.seen = holder.seen ?? named }
          }
          return 77
        }, monotonic: { 1 })))
  holder.lock.withLock { holder.runtime = runtime }
  // A manual cell runs its first slice inside `spawn`, during the runtime's call.
  let cell = try runtime.js.spawn("text(Date.now())")
  guard case .output(.text(let text))? = cell.state.events.first else { throw ParityError("no text") }
  write("reentrant:\(text),\(holder.lock.withLock { holder.seen ?? "" })|")
}

// Print the name each SDK raises for one status of every fold in the contract's `errors` table:
// a file status, an image, a policy, a limit, a snapshot, two cell-only statuses, a spawn and a
// restore below the heap floor, and a finished cell's snapshot.
func errorNames() async throws {
  let runtime = try await Runtime.create(
    Create(tools: [fs(), javascript()], files: [("/work/a", Array("a".utf8)), ("/work/b", Array("b".utf8))]))
  let done = try runtime.js.spawn("text(1)")
  func name(_ run: () async throws -> Void) async -> String {
    do {
      try await run()
      return "ok"
    } catch {
      return String("\(error)".prefix { $0 != "(" })
    }
  }
  var names: [String] = []
  names.append(await name { _ = try await runtime.fs.readText("missing") })
  names.append(await name { try await runtime.fs.copyFile("a", to: "b", exclusive: true) })
  names.append(await name { try Images.validate(Array("not an image".utf8)) })
  names.append(
    await name {
      _ = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(memoryBytes: 1 << 19))]))
    })
  names.append(await name { _ = try runtime.js.spawn("text(1)", SpawnOptions(slice: 1 << 32)) })
  names.append(await name { _ = try runtime.js.restore(Array("not a snapshot".utf8)) })
  names.append(await name { try done.proceed() })
  names.append(await name { try done.resolve(1) })
  let waiting = try runtime.js.spawn("text(await tools.a())")
  let snapshot = try waiting.snapshot()
  names.append(await name { _ = try runtime.js.spawn("text(1)", SpawnOptions(memoryBytes: (1 << 20) - 1)) })
  names.append(await name { _ = try runtime.js.restore(snapshot, memoryBytes: (1 << 20) - 1) })
  names.append(await name { _ = try done.snapshot() })
  write("errors:\(names.joined(separator: ","))|")
}

// The core refuses a host's file time that is not finite or lies past the year 2262.
func fileTimes() async throws {
  let runtime = try await Runtime.create(Create(tools: [fs()], files: [("/work/a", Array("a".utf8))]))
  var results: [String] = []
  for seconds in [Double.nan, 9.3e9, 9.2e9] {
    do {
      try await runtime.fs.utimes("a", atime: seconds, mtime: 0)
      results.append("ok")
    } catch HostError.invalidRange {
      results.append("refused")
    } catch {
      results.append("other")
    }
  }
  write("times:\(results.joined(separator: ","))|")
}

// A run whose task is already cancelled ends with the core's cancelled result.
func cancelledRun() async throws {
  let runtime = try await Runtime.create(Create(tools: [javascript()]))
  let task = Task { () -> String in
    withUnsafeCurrentTask { $0?.cancel() }
    do {
      _ = try await runtime.js.exec("text('started')")
      return "ok"
    } catch RunError.cancelled {
      return "cancelled"
    } catch {
      return "other"
    }
  }
  write("cancel:\(await task.value)|")
}

// Releasing a waiting turn closes its session in the core.
func abandonedTurn() async throws {
  let runtime = try await Runtime.create(Create(tools: [javascript()]))
  let session = try runtime.js.session.create()
  do {
    let turn = try session.spawn("text(await tools.ask('a'))")
    guard turn.state.status == .waiting else { throw ParityError("expected a wait") }
  }
  let line: String
  do {
    _ = try session.spawn("text(1)")
    line = "ok"
  } catch HostError.closed {
    line = "closed"
  } catch {
    line = "other"
  }
  write("session:\(line)|")
}

// A snapshot taken while the host still runs one of the cell's calls fails as busy.
final class CellBox: @unchecked Sendable { var cell: Cell? }

/// Files that answer each request after a wait and log each request, as parity.ts's do.
final class Later: AsyncBackend, @unchecked Sendable {
  private let lock = NSLock()
  /// Keeps writes in the runtime's private tree, as a backend without write methods does.
  let isReadOnly: Bool
  /// The revision a checkpoint binds, if any.
  let revision: String?

  init(readOnly: Bool = false, revision: String? = nil) {
    isReadOnly = readOnly
    self.revision = revision
  }

  var version: String? { revision }

  private var files: [String: [UInt8]] = ["/a.ts": Array("A".utf8), "/c.ts": Array("C".utf8)]
  private var log: [String] = []

  var calls: [String] { lock.withLock { log } }

  func load(_ request: BackendRequest) async throws -> BackendReply {
    let (call, result): (String, Result<BackendReply, BackendError>) = lock.withLock {
      switch request {
      case .read(let path):
        return ("read \(path)", files[path].map { .success(.data($0)) } ?? .failure(.notFound))
      case .write(let path, let data):
        files[path] = data
        return ("write \(path)", .success(.done))
      case .list(let path):
        let entries = files.keys.sorted().map { BackendEntry(name: String($0.dropFirst()), kind: .file) }
        return ("list \(path)", .success(.entries(entries)))
      case .stat(let path):
        if path == "/" { return ("stat /", .success(.stat(BackendStat(kind: .directory)))) }
        if path == "/locked" { return ("stat /locked", .failure(.busy)) }
        let stat = files[path].map { BackendReply.stat(BackendStat(kind: .file, size: UInt64($0.count))) }
        return ("stat \(path)", stat.map { .success($0) } ?? .failure(.notFound))
      case .mkdir(let path): return ("mkdir \(path)", .failure(.notFound))
      case .remove(let path): return ("remove \(path)", .failure(.notFound))
      case .rename(let path, _): return ("rename \(path)", .failure(.notFound))
      case .version: return ("version", .success(.version(revision)))
      case .fetch(let url, _): return ("fetch \(url)", .failure(.storage))
      }
    }
    lock.withLock { log.append(call) }
    try await Task.sleep(nanoseconds: 1_000_000)
    return try result.get()
  }
}

func asyncBackend() async throws {
  let later = Later()
  let runtime = try await Runtime.create(Create(tools: [javascript(), fs(mounts: ["/repo": later])], cwd: "/repo"))
  let read = try await runtime.fs.readFile("a.ts", encoding: "utf8")
  try await runtime.fs.writeFile("b.ts", "B")
  let guest = try await runtime.js.exec(
    "text(await tools.fs.readFile('b.ts', 'utf8') + await tools.fs.readFile('c.ts', 'utf8'))")
  let text = try firstText(guest.output)
  var locked = "none"
  do { _ = try await runtime.fs.stat("locked") } catch HostError.busy { locked = "busy" }
  write("a:\(read)|guest:\(text)|locked:\(locked)|calls:\(later.calls.joined(separator: ","))")
}

func lazyScript() async throws {
  let later = Later(readOnly: true)
  let runtime = try await Runtime.create(
    Create(tools: [javascript(), sh(), python(), fs(mounts: ["/repo": later])], cwd: "/repo"))
  let shell = try await runtime.sh.exec("echo sh >> /work/log; cat a.ts; nosuch; echo $? >> /work/log")
  // A guest's nested shell and Python wait on the unloaded file as the host's do.
  let guest = try await runtime.js.exec(
    #"const s = await tools.sh.exec('cat a.ts; nosuch'); "#
      + #"const p = await tools.py.exec("print(open('c.ts').read(), end='')"); "#
      + #"text(s.stdout + s.exitCode + p.stdout)"#)
  let text = try firstText(guest.output)
  let py = try await runtime.py.exec(
    "open('/work/log', 'a').write('py\\n')\nprint(open('c.ts').read() + input(), end='')", stdin: "!")
  let log = try await runtime.fs.readFile("/work/log", encoding: "utf8")
  let flat = { (text: String) in text.replacingOccurrences(of: "\n", with: "/") }
  write(
    "sh:\(shell.exitCode):\(flat(shell.stdout)):\(flat(shell.stderr))|guest:\(text)|py:\(py.exitCode):\(flat(py.stdout))"
      + "|log:\(flat(log))|calls:\(later.calls.joined(separator: ","))")
}

/// Writable files that record each change's operation ID. A path without bytes is a directory.
final class Ledger: Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var files: [String: [UInt8]?] = [:]
  private var noted: [String] = []
  var seen: [String] { lock.withLock { noted } }

  func read(_ path: String) throws -> [UInt8] {
    try lock.withLock {
      guard let entry = files[path], let data = entry else { throw BackendError.notFound }
      return data
    }
  }

  func list(_ path: String) throws -> [BackendEntry] {
    let prefix = path == "/" ? "/" : path + "/"
    return lock.withLock {
      files.keys.sorted().compactMap { key in
        guard key.hasPrefix(prefix) else { return nil }
        let name = String(key.dropFirst(prefix.count))
        guard !name.contains("/") else { return nil }
        return BackendEntry(name: name, kind: files[key]! == nil ? .directory : .file)
      }
    }
  }

  func stat(_ path: String) throws -> BackendStat {
    if path == "/" { return BackendStat(kind: .directory) }
    return try lock.withLock {
      guard let entry = files[path] else { throw BackendError.notFound }
      guard let data = entry else { return BackendStat(kind: .directory) }
      return BackendStat(kind: .file, size: UInt64(data.count))
    }
  }

  func change(_ request: BackendRequest, operation: String) throws -> BackendReply {
    try lock.withLock {
      switch request {
      case .write(let path, let data):
        noted.append("\(operation) write \(path)")
        files[path] = .some(data)
      case .mkdir(let path):
        noted.append("\(operation) mkdir \(path)")
        files[path] = .some(nil)
      case .rename(let path, let target):
        noted.append("\(operation) rename \(path)")
        guard let entry = files.removeValue(forKey: path) else { throw BackendError.notFound }
        files[target] = .some(entry)
      default: throw BackendError.denied
      }
      return .done
    }
  }
}

// Each change a writable backend receives carries the operation ID of the guest call that makes
// it, and a host's own call carries none.
func operationIDs() async throws {
  let ledger = Ledger()
  let runtime = try await Runtime.create(Create(tools: [fs(backend: ledger), javascript()]))
  let cell = try runtime.js.spawn(
    """
    await tools.fs.writeFile({ path: 'b', data: '2' })
    await tools.fs.mkdir({ path: 'd' })
    await tools.fs.rename({ path: 'b', dest: 'd/b' })
    """, SpawnOptions(id: "turn-1"))
  guard try await cell.next() == nil else { throw ParityError("expected the cell to finish") }
  _ = try await runtime.fs.writeFile("e", "5")
  write("changes:\(ledger.seen.joined(separator: ","))")
}

// A manual cell stops inside a synchronous Node read whose answer lands later, then inside a
// sync action that no handler supplies. Its checkpoint resumes the action's call. Only a worker
// built with `-Dlib=node` runs it.
func blockedSync() async throws {
  // A checkpoint binds the mount's revision.
  let later = Later(readOnly: true, revision: "A")
  let tools = [
    javascript(), fs(mounts: ["/repo": later]), tool("ledger").syncAction("total") { _ in .number(42) },
  ]
  let runtime = try await Runtime.create(Create(tools: tools, cwd: "/repo"))
  let cell = try runtime.js.spawn(
    """
    const fs = require('node:fs')
    fs.appendFileSync('/work/log', 'w')
    const a = fs.readFileSync('a.ts', 'utf8')
    const approved = tools.ledger.approve(a)
    text(a + approved + tools.ledger.total() + fs.readFileSync('/work/log', 'utf8'))
    """, SpawnOptions(id: "turn-1"))
  let load = cell.state.pending.map { call -> String in
    if case .tool(_, let name, _, _, _) = call { return name }
    return "timer"
  }.joined(separator: ",")
  guard let wait = try await cell.next(), case .tool(_, let name, _, _, let operation) = wait.pending.first
  else { throw ParityError("expected a blocked call") }
  let checkpoint = try cell.checkpoint()
  let next = try await Runtime.create(Create(tools: tools, cwd: "/repo"))
  let resumed = try next.js.restore(checkpoint: checkpoint)
  guard let again = try await resumed.next(), case .tool(let id, _, _, _, let resumedId) = again.pending.first
  else { throw ParityError("expected the blocked call") }
  try resumed.resolve(id, true)
  guard try await resumed.next() == nil, let run = try resumed.result()?.get() else {
    throw ParityError("expected a result")
  }
  let text = try firstText(run.output)
  write("load:\(load)|wait:\(name):\(operation)|same:\(resumedId == operation)|output:\(text)")
}

// A scoped view's variables, a write through a link to a read-only file, a pipe at its bound
// and one byte past it, the same narrowing in the view's nested script, and git's refusal of a
// URL remote.
func shellBounds() async throws {
  let runtime = try await Runtime.create(
    Create(
      tools: [javascript(), fs(), sh()], files: [("/work/app/README", []), ("/work/etc/hosts", Array("kept\n".utf8))],
      cwd: "/work/app",
      env: ["STAGE": "prod", "TOKEN": "t0"]))
  let view = try runtime.scope(
    Scope(
      permissions: Permissions(read: ["/work/app", "/work/etc"], write: ["/work/app"], env: ["STAGE"]),
      memoryBytes: 16 << 20))
  let env = try await view.sh.exec(
    #"echo "$STAGE:${TOKEN-unset}"; (pwd); ln -s /work/etc/hosts link; echo pwn > link; cat link"#)
  let at = try await view.sh.exec("yes | head -c 2097152 > at; cat at | tail -c 4194304 | wc -c")
  var over = "ran"
  do {
    _ = try await view.sh.exec("echo >> at; cat at | tail -c 4194304 | wc -c")
  } catch HostError.limit {
    over = "limit"
  }
  let stream = try await view.sh.exec(
    "seq 1 2000000 | tail -c 1048576 | wc -c; seq 1 2000000 | tail -n 2; seq 1 1000000 | tail -n +999999 | wc -l")
  var whole = "ran"
  do {
    _ = try await view.sh.exec("seq 1 2000000 | tail -c 2097152 | wc -c")
  } catch HostError.limit {
    whole = "limit"
  }
  let guest = try firstText(
    try await view.js.exec(
      #"const s = await tools.sh.exec('echo "$STAGE:${TOKEN-unset}"; echo pwn > /work/etc/hosts; cd /work/etc && (pwd)'); "#
        + "const fit = await tools.sh.exec('yes | head -c 1048576 > n; cat n | tail -c 4194304 | wc -c'); "
        + "const past = await tools.sh.exec('yes | head -c 2097153 > n; cat n | tail -c 4194304 | wc -c')"
        + ".then(() => 'ran', e => e.message); "
        + "text(s.exitCode + ':' + s.stdout + s.stderr + fit.stdout + past)"
    ).output)
  let push = try await view.sh.exec(
    "export GIT_AUTHOR_NAME=a GIT_AUTHOR_EMAIL=a@b GIT_COMMITTER_NAME=a GIT_COMMITTER_EMAIL=a@b; "
      + "git init -q -b main r && cd r && echo a > f && git add f && git commit -qm a; "
      + "git push https://api.example.org/r.git main; echo $?")
  let flat = { (text: String) in text.replacingOccurrences(of: "\n", with: "/") }
  write(
    "env:\(env.exitCode):\(flat(env.stdout)):\(flat(env.stderr))|at:\(flat(at.stdout))|over:\(over)"
      + "|stream:\(flat(stream.stdout))|whole:\(whole)|nested:\(flat(guest))"
      + "|push:\(flat(push.stdout + push.stderr))")
}

// A cell's nested scripts borrow half the fuel it holds and repay what they leave, so they share
// its 2,000,000 fuel, and a script sits one level below its cell.
func nestedBudget() async throws {
  let loop = "i=0; while [ $i -lt 40000 ]; do i=$((i+1)); done"
  let runtime = try await Runtime.create(
    Create(tools: [javascript(), fs(), sh(), python()], fuel: 10_000_000_000))
  let alone = { (fuel: UInt64) async throws -> String in
    do {
      _ = try await runtime.scope(Scope(fuel: fuel)).sh.exec(loop)
      return "ok"
    } catch HostError.limit {
      return "limit"
    }
  }
  let nested = try firstText(
    try await runtime.scope(Scope(fuel: 2_000_000)).js.exec(
      #"""
      const why = e => e.message
      const a = await tools.sh.exec('while :; do :; done').catch(why)
      const b = await tools.py.exec('while True: pass').catch(why)
      const c = await tools.sh.exec('\#(loop)').then(() => 'ok', why)
      const d = await tools.sh.exec('echo $((6 * 7))').then(r => r.stdout.trim(), why)
      text([a, b, c, d].join('/'))
      """#
    ).output)
  // Each cell in the chain starts a copy of itself one level down and passes up its text.
  let depth = try firstText(
    try await runtime.js.exec(
      #"""
      const chain = `import * as cell from 'zembed:cell'
      const c = cell.context
      if (c.n > 0) {
        const r = await tools.js.exec(c.chain, { context: { ...c, n: c.n - 1 } })
        text(r.status === 'ok' ? r.output[0].text : r.status + ':' + r.limit)
      } else text(await tools.sh.exec('echo sh').then(r => r.stdout.trim(), e => e.message))`
      const level = async n => {
        const r = await tools.js.exec(chain, { context: { chain, n: n - 1 } })
        return r.status === 'ok' ? r.output[0].text : r.status
      }
      text([await level(15), await level(16)].join('/'))
      """#
    ).output)
  write("alone:\(try await alone(400_000))/\(try await alone(1_000_000))|nested:\(nested)|depth:\(depth)")
}

// Shell and Python commit to a store without a checkpoint, a takeover fences the old owner,
// and a shell wait resumes in the new owner under its journaled operation ID.
func storedScripts() async throws {
  let store = try Store.memory()
  let tools = [javascript(), sh(), python(), fs()]
  let old = try await Runtime.create(Create(store: store, tools: tools))
  _ = try await old.sh.exec("printf 120 >> n")
  _ = try await old.py.exec("v = int(open('n').read())\nopen('n', 'w').write(str(v + 8))")
  let order = try old.sh.spawn("printf A >> log; hand build; cat n log", ScriptOptions(id: "turn-1"))
  guard let wait = try await order.next(), case .tool(_, _, _, _, let operation) = wait.pending.first
  else { throw ParityError("expected one command") }
  let checkpoint = try order.checkpoint()
  // The old owner dies at the pending action without closing.
  let next = try await Runtime.restore(Create(store: store, tools: tools))
  let n = try firstText(try await next.js.exec("text(await tools.fs.readFile('n', 'utf8'))").output)
  var fenced = false
  do {
    _ = try await old.sh.exec("printf 9 >> n")
  } catch HostError.ownershipLost {
    fenced = true
  }
  let resumed = try next.sh.restore(checkpoint: checkpoint)
  guard let again = try await resumed.next(), case .tool(let id, _, _, _, let resumedId) = again.pending.first
  else { throw ParityError("expected one command") }
  try resumed.resolve(id, ["status": 0, "stdout": "built\n"])
  guard try await resumed.next() == nil, let value = try resumed.result()?.get().value,
    let code = value["exitCode"]?.number, let stdout = value["stdout"]?.string
  else { throw ParityError("expected a result") }
  let flat = stdout.replacingOccurrences(of: "\n", with: "/")
  write("n:\(n)|fenced:\(fenced)|operation:\(operation)|same:\(resumedId == operation)|result:\(Int(code)):\(flat)")
}

/// The shared handoff case's backend: one file `/main` at "A", revision "A", read-only.
struct Pinned: Backend {
  func read(_ path: String) throws -> [UInt8] {
    guard path == "/main" else { throw BackendError.notFound }
    return Array("A".utf8)
  }
  func list(_ path: String) throws -> [BackendEntry] { [BackendEntry(name: "main", kind: .file)] }
  func stat(_ path: String) throws -> BackendStat {
    switch path {
    case "/": return BackendStat(kind: .directory)
    case "/main": return BackendStat(kind: .file, size: 1)
    default: throw BackendError.notFound
    }
  }
  var isReadOnly: Bool { true }
  var version: String? { "A" }
}

/// Each operation ID an `ops` action receives, in arrival order.
final class Seen: @unchecked Sendable {
  let lock = NSLock()
  var ids: [String] = []
  func add(_ id: String) { lock.withLock { ids.append(id) } }
}

func handoff() async throws {
  let seen = Seen()
  let ops = tool("ops")
    .action("leaf") { call, _ in
      seen.add(call.operationId)
      return .number(1)
    }
    .action("nest") { call, _ in
      seen.add(call.operationId)
      return try await call.runtime.invoke("ops.leaf")
    }
  let brain = try await Runtime.create(
    Create(tools: [javascript(), fs(mounts: ["/repo": Pinned()]), ops], cwd: "/repo"))
  let hand = try await Runtime.create(Create(tools: [fs(mounts: ["/repo": Pinned()])], cwd: "/repo"))
  _ = try await brain.js.exec(
    #"await tools.ops.leaf(); await tools.js.exec("await tools.ops.leaf()"); await tools.ops.nest()"#,
    Exec(id: "turn-1"))
  let shown = { (applied: Applied) -> String in
    switch applied {
    case .committed(let paths, let version):
      return "committed:\(paths.joined(separator: ","))@\(version ?? "")"
    case .conflict(let paths, let version):
      return "conflict:\(paths.joined(separator: ","))@\(version ?? "")"
    }
  }
  try await brain.fs.writeFile("main", "brain-v1")
  let base = try await brain.fs.changes("/repo")
  let start = shown(try await hand.fs.apply("/repo", base, base: try await hand.fs.changes("/repo")))
  try await brain.fs.writeFile("main", "brain-v2")
  try await hand.fs.writeFile("result", "passed")
  let applied = shown(try await brain.fs.apply("/repo", try await hand.fs.changes("/repo"), base: base))
  let main = try await brain.fs.readFile("main", encoding: "utf8")
  try await hand.fs.writeFile("main", "hand")
  let reply = try await hand.fs.changes("/repo")
  let clash = shown(try await brain.fs.apply("/repo", reply, base: base))
  var moved = base
  moved.version = "B"
  let stale = shown(try await brain.fs.apply("/repo", reply, base: moved))
  let ids = seen.lock.withLock { seen.ids.joined(separator: ",") }
  write("ops:\(ids)|start:\(start)|apply:\(applied)|main:\(main)|clash:\(clash)|stale:\(stale)")
}

/// The metadata case's backend: `/sql` at 0o750 with `q.sql` at 0o755 and `deep/c.sql`, and a
/// link `/latest` to `sql/q.sql`, each stamped at 1,700,000,000,000 ms. It counts reads.
final class Tree: Backend, @unchecked Sendable {
  let lock = NSLock()
  var reads = 0
  static let files = ["/latest": "sql/q.sql", "/sql/deep/c.sql": "select 2;", "/sql/q.sql": "select 1;"]
  static let directories: Set<String> = ["/", "/sql", "/sql/deep"]

  static func kind(_ path: String) -> BackendEntry.Kind {
    directories.contains(path) ? .directory : path == "/latest" ? .symlink : .file
  }

  static func parent(_ path: String) -> String {
    guard let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
    return String(path[..<slash])
  }

  func read(_ path: String) throws -> [UInt8] {
    lock.withLock { reads += 1 }
    guard let data = Tree.files[path] else { throw BackendError.notFound }
    return Array(data.utf8)
  }
  func list(_ path: String) throws -> [BackendEntry] {
    (Tree.directories.subtracting(["/"]).sorted() + Tree.files.keys.sorted())
      .filter { Tree.parent($0) == path }
      .map { BackendEntry(name: String($0[$0.index(after: $0.lastIndex(of: "/")!)...]), kind: Tree.kind($0)) }
  }
  func stat(_ path: String) throws -> BackendStat {
    guard Tree.directories.contains(path) || Tree.files[path] != nil else { throw BackendError.notFound }
    let mode: UInt32? = path == "/sql" ? 0o750 : path == "/sql/q.sql" ? 0o755 : nil
    return BackendStat(
      kind: Tree.kind(path), size: UInt64(Tree.files[path]?.utf8.count ?? 0), mode: mode,
      modified: Date(timeIntervalSince1970: 1_700_000_000))
  }
  var isReadOnly: Bool { true }
  var version: String? { "v1" }
}

func mountMetadata() async throws {
  let tree = Tree()
  let runtime = try await Runtime.create(Create(tools: [sh(), fs(mounts: ["/repo": tree])], cwd: "/repo"))
  let q = try await runtime.fs.stat("sql/q.sql")
  let link = try await runtime.fs.lstat("latest").mode
  let target = try await runtime.fs.readlink("latest")
  let content = try await runtime.fs.readFile("latest", encoding: "utf8")
  try await runtime.fs.chmod("sql/q.sql", mode: 0o600)
  let chmod = try await runtime.fs.stat("sql/q.sql").mode
  tree.lock.withLock { tree.reads = 0 }
  try await runtime.fs.rename("sql", to: "queries")
  let before = tree.lock.withLock { tree.reads }
  _ = try await runtime.fs.readFile("queries/deep/c.sql", encoding: "utf8")
  try await runtime.fs.writeFile("/work/todo", "ship")
  try await runtime.fs.symlink("/work/todo", path: "todo")
  let todo = try await runtime.fs.readFile("todo", encoding: "utf8")
  var exdev = "none"
  do { try await runtime.fs.rename("queries", to: "/work/q") } catch HostError.crossDevice { exdev = "cross-device" }
  let shell = try await runtime.sh.exec("mv queries/deep queries/inner && ls queries")
  let edits = try await runtime.fs.changes("/repo")
  let octal = { (n: UInt32) in String(n, radix: 8) }
  let after = tree.lock.withLock { tree.reads }
  let parts = [
    "q:\(octal(q.mode)):\(Int64(q.mtimeMs))", "latest:\(octal(link)):\(target):\(content)",
    "chmod:\(octal(chmod))", "reads:\(before),\(after)", "todo:\(todo)", "exdev:\(exdev)",
    "sh:\(shell.exitCode):\(shell.stdout.replacingOccurrences(of: "\n", with: "/"))",
    "files:\(edits.files.keys.sorted().joined(separator: ","))",
    "deleted:\(edits.deleted.joined(separator: ","))",
    "links:\(edits.links.keys.sorted().map { "\($0)>\(edits.links[$0]!)" }.joined(separator: ","))",
    "modes:\(edits.modes.keys.sorted().map { "\($0):\(octal(edits.modes[$0]!))" }.joined(separator: ","))",
    "moved:\(edits.moved.keys.sorted().map { "\($0)<\(edits.moved[$0]!)" }.joined(separator: ","))",
  ]
  write(parts.joined(separator: "|"))
}

/// A GitHub repository at an async create, against replies written by hand from GitHub's
/// REST and raw APIs. Every answer lands later, as an HTTP client's would.
final class Asked: @unchecked Sendable {
  let lock = NSLock()
  var log: [String] = []
}

func githubRepository() async throws {
  let commit = "0123456789abcdef0123456789abcdef01234567"
  let api = "https://api.github.com/repos/wevm/demo"
  let raw = "https://raw.githubusercontent.com/wevm/demo/\(commit)"
  let tree = """
    {"sha":"4412907cd448bb098cc102634288c71090ba14b0","truncated":false,"tree":[\
    {"mode":"100644","path":"README.md","sha":"45b983be36b73c0788dc9cbcb76cbb80fc7bb057","size":3,"type":"blob"},\
    {"mode":"040000","path":"src","sha":"7852b8ae2b8ef113cb026e4c03eb0a1c5c24fa92","type":"tree"},\
    {"mode":"100644","path":"src/a.ts","sha":"41715495f45f651e6cf7d38f58a3d512abcfa440","size":19,"type":"blob"}]}
    """
  let person = #"{"date":"2023-11-14T22:13:20Z","email":"ann@example.com","name":"Ann"}"#
  let commits = """
    [{"sha":"\(commit)","parents":[{"sha":"\(String(repeating: "3", count: 40))"}],"commit":{\
    "author":\(person),"committer":\(person),"message":"Start",\
    "tree":{"sha":"4412907cd448bb098cc102634288c71090ba14b0"}}}]
    """
  let older = """
    [{"sha":"\(String(repeating: "3", count: 40))","parents":[{"sha":"\(String(repeating: "4", count: 40))"}],\
    "commit":{"author":\(person),"committer":\(person),"message":"Older","tree":{"sha":"4412907cd448bb098cc102634288c71090ba14b0"}}}]
    """
  let replies: [String: [UInt8]] = [
    "\(api)/commits/main": Array(commit.utf8),
    "\(api)/commits?sha=\(commit)&per_page=1&page=1": Array(commits.utf8),
    "\(api)/commits?per_page=1&sha=\(String(repeating: "3", count: 40))": Array(older.utf8),
    "\(api)/git/trees/\(commit)?recursive=1": Array(tree.utf8),
    "\(raw)/README.md": Array("hi\n".utf8),
    "\(raw)/src/a.ts": Array("export const a = 1\n".utf8),
  ]
  let asked = Asked()
  let fetch: GitHub.Fetch = { url, headers in
    asked.lock.withLock { asked.log.append(headers["Authorization"].map { "\(url) \($0)" } ?? url) }
    try await Task.sleep(nanoseconds: 1_000_000)
    return replies[url].map { (200, $0) } ?? (404, Array("Not Found".utf8))
  }
  let repo = GitHub(Repository(owner: "wevm", repo: "demo", ref: "main", preload: ["*.md"], history: 1), fetch: fetch)
  let runtime = try await Runtime.create(Create(tools: [fs(mounts: ["/repo": repo]), sh()], cwd: "/repo"))
  let readme = try await runtime.fs.readFile("README.md", encoding: "utf8")
  let a = try await runtime.fs.readFile("src/a.ts", encoding: "utf8")
  let version = try await runtime.fs.changes("/repo").version ?? ""
  let shallow = try await runtime.fs.readFile(".git/shallow", encoding: "utf8")
  let git = try await runtime.sh.exec("git log -1 --format=\"%an %at %s\"; echo hello > README.md; git status --short")
  let gone = GitHub(Repository(owner: "wevm", repo: "gone", token: "t0k"), fetch: fetch)
  var code = "none"
  do { _ = try await Runtime.create(Create(tools: [fs(mounts: ["/gone": gone])])) } catch HostError.notFound {
    code = "not-found"
  } catch { code = "other" }
  let log = asked.lock.withLock { asked.log.joined(separator: ",") }
  let trim = { (text: String) in text.trimmingCharacters(in: .whitespacesAndNewlines) }
  write("readme:\(trim(readme))|a:\(trim(a))|version:\(version)|shallow:\(trim(shallow))|log:\(trim(git.stdout))|gone:\(code)|asked:\(log)")
}

/// The live mount worker of the shared case: one file `/log`, a journal keyed by ID, and an
/// epoch check before the journal.
actor ParityJournal: LiveWorker {
  static let identity = LiveBinding(tenant: "team", provider: "local", workspace: "project", incarnation: "one")
  var epoch: UInt32 = 0
  var file = LiveReply(bytes: Array("A".utf8), revision: 1)
  var entries: [String: (request: LiveRequest, reply: LiveReply)] = [:]
  var calls: [String] = []

  func binding() async throws -> LiveBinding { Self.identity }

  func claim(_ expected: LiveBinding?, grants: LiveGrants) async throws -> UInt32 {
    calls.append("claim \(grants.read) \(grants.write) \(grants.maxBytes)")
    epoch += 1
    return epoch
  }

  func execute(epoch: UInt32, _ request: LiveRequest) async throws -> LiveReply {
    calls.append("\(request.op) \(request.id) \(request.path)")
    guard epoch == self.epoch else { throw LiveError.fenced }
    if let prior = entries[request.id] {
      guard prior.request.op == request.op, prior.request.bytes == request.bytes else { throw LiveError.conflict }
      return prior.reply
    }
    if request.op == .replace, request.expectedRevision != file.revision { throw LiveError.conflict }
    let base = request.op == .replace ? [] : file.bytes
    file = LiveReply(bytes: base + request.bytes, revision: file.revision + (request.op == .read ? 0 : 1))
    entries[request.id] = (request, file)
    return file
  }
}

// A live mount's claims, fencing and saved replies, as the TypeScript case records them.
func liveMount() async throws {
  let journal = ParityJournal()
  let runtime = try await Runtime.create(
    Create(tools: [
      javascript(), fs(mounts: ["/w": live(binding: ParityJournal.identity, maxBytes: 16, worker: journal)]),
    ]))
  func code(_ effect: () async throws -> LiveReply) async -> String {
    do {
      _ = try await effect()
      return "none"
    } catch let error as HostError {
      return "\(error)"
    } catch { return "other" }
  }
  let shown = { (reply: LiveReply) in "\(String(decoding: reply.bytes, as: UTF8.self))@\(reply.revision)" }
  let append = { (id: String, text: String) in LiveRequest(id: id, path: "/w/log", op: .append, bytes: Array(text.utf8)) }
  let guest = try await runtime.js.exec(
    "try { await tools.fs.readFile('/w/log', 'utf8') } catch (e) { text(e.message) }")
  let first = try await runtime.fs.claim("/w")
  let one = shown(try await first.execute(append("b", "B")))
  let stale = await code {
    try await first.execute(LiveRequest(id: "stale", path: "/w/log", op: .replace, bytes: [88], expectedRevision: 1))
  }
  let second = try await runtime.fs.claim("/w")
  let fenced = await code { try await first.execute(append("b", "B")) }
  let bulk = try await second.bulk([append("c", "C"), append("b", "B")]).map(shown).joined(separator: ",")
  let reused = await code { try await second.execute(append("b", "D")) }
  let reader = try runtime.scope(Scope(permissions: Permissions(read: ["/w"], write: [])))
  let session = try await reader.fs.claim("/w")
  let denied = await code { try await session.execute(append("e", "E")) }
  let calls = await journal.calls.joined(separator: ",")
  // A worker with only `execute` takes the core's epochs, and the core fences the old session.
  let epochs = ParityPlain()
  let plain = try await Runtime.create(
    Create(tools: [fs(mounts: ["/x": live(maxBytes: 16, worker: epochs)])]))
  let old = try await plain.fs.claim("/x")
  let current = try await plain.fs.claim("/x")
  let atX = LiveRequest(id: "x", path: "/x/log", op: .append)
  let core = await code { try await old.execute(atX) }
  _ = try await current.execute(atX)
  let seen = await epochs.epochs.map(String.init).joined(separator: ",")
  write(
    "guest:\(try firstText(guest.output))|first:\(one)|stale:\(stale)|fenced:\(fenced)|bulk:\(bulk)"
      + "|reused:\(reused)|reader:\(denied)|calls:\(calls)|core:\(core),\(seen)")
}

/// A live worker with only `execute`, which records each epoch it receives.
actor ParityPlain: LiveWorker {
  var epochs: [UInt32] = []

  func execute(epoch: UInt32, _ request: LiveRequest) async throws -> LiveReply {
    epochs.append(epoch)
    return LiveReply(bytes: [65], revision: 1)
  }
}

func busy() async throws {
  let box = CellBox()
  let line = Line()
  let runtime = try await Runtime.create(
    Create(tools: [
      javascript(),
      tool("t").action("wait") { _, _ in
        do {
          _ = try box.cell?.snapshot()
          line.add("busy:none")
        } catch HostError.busy {
          line.add("busy:busy")
        }
        return 1
      },
    ]))
  box.cell = try runtime.js.spawn("text(await tools.t.wait())")
  while try await box.cell?.next() != nil {}
  write(line.value)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let mode = args.first else { throw ParityError("missing source") }
let rest = Array(args.dropFirst())
switch mode {
case "--lib": try await library(rest)
case "--image-build": try buildImage(rest)
case "--image-run": try await runImage(rest.first ?? "")
case "--declarations": try await declarations()
case "--locales": try await locales()
case "--sources": try await sources(rest.first ?? "")
case "--rules": try await rules()
case "--replies": try await failedCalls()
case "--limits": try await cellLimits()
case "--times": try await fileTimes()
case "--errors": try await errorNames()
case "--reentrant": try await reentrant()
case "--cancel": try await cancelledRun()
case "--abandoned-turn": try await abandonedTurn()
case "--manual": try await manual(rest[0], rest[1], stdin())
case "--incompatible": try await incompatible(rest[0], stdin())
case "--busy": try await busy()
case "--python":
  // Python reads and writes the seeded file with `x` on stdin.
  let runtime = try await Runtime.create(
    Create(tools: [fs(), python()], files: [("/work/data.txt", Array("3\n4\n".utf8))]))
  let result = try await runtime.py.exec(rest.first ?? "", stdin: "x")
  write("\(result.exitCode)|\(result.stdout)|\(result.stderr)")
case "--shared": try await shared(rest[0], rest[1])
case "--host-commands": try await hostCommands(rest.first ?? "")
case "--inspect": try await inspect(rest.first ?? "")
case "--async-backend": try await asyncBackend()
case "--lazy-script": try await lazyScript()
case "--blocked-sync": try await blockedSync()
case "--operation-ids": try await operationIDs()
case "--shell-bounds": try await shellBounds()
case "--nested-budget": try await nestedBudget()
case "--github": try await githubRepository()
case "--live": try await liveMount()
case "--handoff": try await handoff()
case "--mount-metadata": try await mountMetadata()
case "--stored-scripts": try await storedScripts()
default:
  let runtime = try await Runtime.create()
  guard let second = rest.first else { throw ParityError("missing slice") }
  switch mode {
  case "--drain":
    let cell = try runtime.js.spawn(second)
    let ids = rest[1].split(separator: ",").compactMap { UInt32($0) }
    guard let first = ids.first else { throw ParityError("missing id") }
    let retained = try cell.resolve(first, .number(Double(first)))
    do {
      try cell.reject(first, "duplicate")
      throw ParityError("duplicate reply")
    } catch HostError.unknownCall {}
    for id in ids.dropFirst() { try cell.resolve(id, .number(Double(id))) }
    write(describe(retained) + describe(cell.state))
  case "--fresh": try await fresh(runtime, second)
  case "--nested": write(try firstText(try await runtime.js.exec(second).output))
  default:
    let input = stdin()
    switch mode {
    case "--loop": try await looped(runtime, second, input)
    case "--replay": try replayed(runtime, second, input)
    case "--admission": try await admission(runtime, second, rest.count > 1 ? rest[1] : "")
    default:
      guard let slice = UInt64(second) else { throw ParityError("bad slice") }
      if rest.count > 1 {
        try session(runtime, mode, slice, rest[1], input)
      } else {
        try cell(runtime, mode, slice, input)
      }
    }
  }
}
