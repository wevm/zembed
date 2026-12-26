import CZembed
import Foundation

// Drives one job by step and settle: the core runs what it can, and each work item runs here as
// a child task whose reply settles its token (specs/core/006-host-abi).
enum Driver {
  enum Stop {
    /// The run ended with this result.
    case done(Json)
    /// Only the host's own calls remain, as `Cell.next` returns them.
    case idle(Json)
  }

  static func run(_ job: OpaquePointer, handle: Handle, onEvent: (@Sendable (Event) -> Void)?) async throws
    -> Stop
  {
    let wake = AsyncStream<Void>.makeStream()
    let id = handle.shared.register { wake.continuation.yield() }
    defer { handle.shared.unregister(id) }
    return try await withThrowingTaskGroup(of: (UInt64, String).self) { group in
      defer { group.cancelAll() }
      // The waker returns token 0, which settles nothing, so the next step sees a close.
      group.addTask {
        var events = wake.stream.makeAsyncIterator()
        _ = await events.next()
        return (0, "{}")
      }
      while true {
        // The core ends an exec run with its cancelled result, and another job stops here.
        if Task.isCancelled, zembed_job_cancel(job) != 0 { throw RunError.cancelled }
        var out = zembed_buf(ptr: nil, len: 0)
        let status = zembed_job_step(job, &out)
        let step = Core.json(out)
        try Core.check(status)
        if let onEvent { for event in Event.list(step["events"]) { onEvent(event) } }
        for item in step["work"]?.array ?? [] { start(item, handle: handle, in: &group) }
        switch step["progress"]?.string {
        case "done": return .done(step["result"] ?? .null)
        case "idle" where step["state"] != nil: return .idle(step["state"]!)
        case "slice": continue
        default: break
        }
        // A child throws only when cancellation interrupts its wait.
        guard let (token, reply) = try? await group.next(), !Task.isCancelled else {
          if Task.isCancelled, zembed_job_cancel(job) == 0 { continue }
          throw RunError.cancelled
        }
        if token == 0 {
          group.addTask {
            var events = wake.stream.makeAsyncIterator()
            _ = await events.next()
            return (0, "{}")
          }
          continue
        }
        try Core.check(Core.with(reply) { zembed_job_settle(job, token, $0) }, cell: true)
      }
    }
  }

  static func start(_ item: Json, handle: Handle, in group: inout ThrowingTaskGroup<(UInt64, String), Error>) {
    let token = UInt64(item["token"]?.number ?? 0)
    switch item["type"]?.string {
    case "timer":
      let delay = UInt64(item["delayMs"]?.number ?? 0)
      group.addTask {
        try await Task.sleep(nanoseconds: delay * 1_000_000)
        return (token, "{\"fired\":true}")
      }
    // A load settles as a timer once every answer a backend owes has landed.
    case "load":
      let loads = handle.shared.host.loads
      group.addTask {
        await loads.loaded()
        return (token, "{\"fired\":true}")
      }
    case "fetch":
      let url = item["url"]?.string ?? ""
      let transport = handle.shared.transport
      group.addTask {
        guard let transport else { return (token, "{\"unsupported\":true}") }
        do {
          let response = try await transport(Request(url: url, maxBody: Bounds.maxBodyBytes))
          let reply: Json = [
            "status": .number(Double(response.status)), "location": .string(response.location),
            "body": .string(Base64.encode(response.body)),
          ]
          return (token, reply.text)
        } catch let error as ToolError {
          return (token, Json.object(["status": 0, "message": .string(error.message)]).text)
        } catch {
          return (token, "{\"failed\":true}")
        }
      }
    default:
      let name = item["name"]?.string ?? ""
      let raw = OpaquePointer(bitPattern: UInt(item["view"]?.number ?? 0))!
      let view = View(handle: Handle(raw: raw, shared: handle.shared, owner: handle.owner ?? handle))
      let invocation = Invocation(
        runtime: view, id: UInt32(item["id"]?.number ?? 0), name: name, omitted: item["omitted"] == .bool(true),
        operationId: item["operationId"]?.string ?? "")
      let input = item["input"] ?? .null
      let action = handle.shared.actions[name]
      group.addTask {
        guard let action else { return (token, "{\"failed\":true}") }
        do {
          let value = try await action(invocation, input)
          return (token, Json.object(["value": value]).text)
        } catch let error as ToolError {
          return (token, Json.object(["message": .string(error.message)]).text)
        } catch {
          return (token, "{\"failed\":true}")
        }
      }
    }
  }

  /// Drives a fresh run or a turn to its end and splits its result.
  static func finish(
    _ job: OpaquePointer, handle: Handle, onEvent: (@Sendable (Event) -> Void)? = nil
  ) async throws -> Run {
    defer { zembed_job_release(job) }
    guard case .done(let result) = try await run(job, handle: handle, onEvent: onEvent) else {
      throw RunError.host(.notPaused)
    }
    return try RunError.result(result).get()
  }
}

/// Fresh runs on one view.
public struct Scoped: Sendable {
  let handle: Handle

  /// Runs a fresh module. It returns the run, or throws `RunError` with the output before a stop.
  public func exec(_ source: String, _ options: Exec = Exec()) async throws -> Run {
    var job: OpaquePointer?
    let status = Core.with(source) { text in
      Core.with(options.json.text) { zembed_runtime_exec(handle.raw, text, $0, &job) }
    }
    if let error = hostError(status) { throw error }
    return try await Driver.finish(job!, handle: handle, onEvent: options.onEvent)
  }
}

/// A repeatable cell's seed and start time. The cell's clock reads the runtime's clock in whole
/// milliseconds, never earlier than `startedAt` or a settled call's `now`, and records each
/// reading in its answers. `Math.random` and crypto bytes draw from `seed`, which crosses as
/// decimal text so every bit reaches the core.
public struct Deterministic: Sendable {
  public var seed: UInt64
  /// Milliseconds since the Unix epoch.
  public var startedAt: Double

  public init(seed: UInt64, startedAt: Double) {
    self.seed = seed
    self.startedAt = startedAt
  }
}

/// `auto` fires timers inside `next`. `manual` leaves each timer pending for the host.
public enum Timers: String, Sendable { case auto, manual }

/// Options of a manual cell.
public struct SpawnOptions: Sendable {
  /// JSON the guest reads as `ALL_TOOLS`, independent of the source.
  public var allTools: Json? = nil
  public var context: Json? = nil
  public var bytes: [String: [UInt8]] = [:]
  public var deterministic: Deterministic? = nil
  public var typescript: Bool? = nil
  public var memoryBytes: UInt64? = nil
  public var maxChecks: UInt64? = nil
  /// Zero means no slicing.
  public var slice: UInt64? = nil
  /// Initial values for `load`, in the order `Object.entries` lists them.
  public var stored: JsonObject = [:]
  /// Room in bytes for additional writes. Defaults to the runtime's, 1,048,576 bytes.
  public var storageBytes: UInt32? = nil
  public var timers: Timers = .auto
  /// Answers from `Cell.takeAnswers` to replay before `spawn` returns. A waiting first stop
  /// reports the values the cell holds as store events, as a restore does, and no other events.
  public var answers: [Answer] = []
  /// Names the run, which starts every operation ID of its calls. A replay with `answers` takes
  /// the recorded run's id and throws `diverged` without one. An id with `/` throws
  /// `unsupported`. A checkpoint keeps it. `nil` takes 16 random hex digits.
  public var id: String? = nil

  public init(
    allTools: Json? = nil, context: Json? = nil, bytes: [String: [UInt8]] = [:], deterministic: Deterministic? = nil,
    typescript: Bool? = nil, memoryBytes: UInt64? = nil, maxChecks: UInt64? = nil, slice: UInt64? = nil,
    stored: JsonObject = [:], storageBytes: UInt32? = nil, timers: Timers = .auto, answers: [Answer] = [],
    id: String? = nil
  ) {
    self.id = id
    self.stored = stored
    self.storageBytes = storageBytes
    self.allTools = allTools
    self.context = context
    self.bytes = bytes
    self.deterministic = deterministic
    self.typescript = typescript
    self.memoryBytes = memoryBytes
    self.maxChecks = maxChecks
    self.slice = slice
    self.timers = timers
    self.answers = answers
  }

  var json: Json {
    var limits: JsonObject = [:]
    if let memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
    if let maxChecks { limits["maxChecks"] = .number(Double(maxChecks)) }
    if let slice { limits["slice"] = .number(Double(slice)) }
    var fields: JsonObject = [
      "bytes": handles(bytes), "limits": .object(limits), "timers": .string(timers.rawValue),
      "answers": .array(answers.map(\.json)), "stored": .object(stored),
    ]
    if let storageBytes { fields["storageBytes"] = .number(Double(storageBytes)) }
    if let id { fields["id"] = .string(id) }
    if let allTools { fields["allTools"] = allTools }
    if let context { fields["context"] = context }
    if let typescript { fields["typescript"] = .bool(typescript) }
    if let deterministic {
      fields["deterministic"] = ["seed": .string(String(deterministic.seed)), "startedAt": .number(deterministic.startedAt)]
    }
    return .object(fields)
  }
}

/// A reply to a saved call. The first pass delivers replies in array order.
public enum Reply: Sendable {
  /// Fulfill a call or fire a timer.
  case resolve(UInt32, Json, now: Double? = nil)
  /// Throw an error in the guest.
  case reject(UInt32, String, now: Double? = nil)

  var json: Json {
    var item: JsonObject
    switch self {
    case .resolve(let id, let value, let now):
      item = ["id": .number(Double(id)), "value": value]
      if let now { item["now"] = .number(now) }
    case .reject(let id, let message, let now):
      item = ["id": .number(Double(id)), "message": .string(message)]
      if let now { item["now"] = .number(now) }
    }
    return .object(item)
  }
}

extension Handle {
  /// Throws a restore's status. A stale snapshot carries the core's locale refusal, if any.
  func checkRestore(_ status: Int32) throws {
    if case .staleSnapshot(_)? = hostError(status, cell: true) {
      let text = (try? Core.buffer { zembed_runtime_refusal(raw, $0) }) ?? []
      throw HostError.staleSnapshot(String(decoding: text, as: UTF8.self))
    }
    try Core.check(status, cell: true)
  }

  func spawn(_ source: String, options: Json) throws -> Cell {
    var job: OpaquePointer?
    let status = Core.with(source) { text in
      Core.with(options.text) { zembed_runtime_spawn(raw, text, $0, &job) }
    }
    try Core.check(status, cell: true)
    return Cell(job: job!, handle: self)
  }

  func restore(_ checkpoint: [UInt8], language: String, replies: [Reply]) throws -> Cell {
    var job: OpaquePointer?
    try checkRestore(Core.with(language) { name in
      Core.with(checkpoint) { bytes in
        Core.with(Json.array(replies.map(\.json)).text) {
          zembed_runtime_restore_checkpoint(raw, name, bytes, $0, &job)
        }
      }
    })
    return Cell(job: job!, handle: self)
  }
}

/// Inputs for a manual shell or Python cell.
public struct ScriptOptions: Sendable {
  public var stdin: String
  public var argv: [String]
  /// Shell commands that go to the host as `sh.command`, though the runtime provides them, such
  /// as `grep`. At most 64. A script still finds its own functions, a builtin such as `echo`,
  /// and `sh` first. Python refuses them as unsupported.
  public var hostCommands: [String]
  public var deterministic: Deterministic?
  public var answers: [Answer]
  /// Names the run, as `SpawnOptions.id` does.
  public var id: String?

  public init(
    stdin: String = "", argv: [String] = [], deterministic: Deterministic? = nil, answers: [Answer] = [],
    id: String? = nil, hostCommands: [String] = []
  ) {
    self.id = id
    self.hostCommands = hostCommands
    self.stdin = stdin
    self.argv = argv
    self.deterministic = deterministic
    self.answers = answers
  }

  func json(_ language: String) -> Json {
    var fields: JsonObject = [
      "language": .string(language), "stdin": .string(stdin), "argv": .array(argv.map(Json.string)),
      "answers": .array(answers.map(\.json)), "hostCommands": .array(hostCommands.map(Json.string)),
    ]
    if let id { fields["id"] = .string(id) }
    if let deterministic {
      fields["deterministic"] = ["seed": .string(String(deterministic.seed)), "startedAt": .number(deterministic.startedAt)]
    }
    return .object(fields)
  }
}

extension Shell {
  /// Run until a command needs a host reply.
  public func spawn(_ source: String, _ options: ScriptOptions = ScriptOptions()) throws -> Cell {
    try handle.spawn(source, options: options.json("sh"))
  }

  /// Resume the saved shell wait without running commands.
  public func restore(checkpoint: [UInt8], replies: [Reply] = []) throws -> Cell {
    try handle.restore(checkpoint, language: "sh", replies: replies)
  }
}

extension Python {
  /// Run until a Python tool or a host module needs a reply. Before any guest code runs, a
  /// source whose imports name a module the machine lacks, such as `numpy`, yields the whole
  /// script as `py.command` with `source`, `argv`, `stdin`, `cwd` and `modules`. The reply
  /// `{status, stdout, stderr}` becomes the result. A rejection runs the source in the cell,
  /// which then raises `ModuleNotFoundError`.
  public func spawn(_ source: String, _ options: ScriptOptions = ScriptOptions()) throws -> Cell {
    try handle.spawn(source, options: options.json("py"))
  }

  /// Resume the saved Python wait without running tools.
  public func restore(checkpoint: [UInt8], replies: [Reply] = []) throws -> Cell {
    try handle.restore(checkpoint, language: "py", replies: replies)
  }
}

/// Fresh runs, manual cells and sessions on the owner's view.
public struct JavaScript: Sendable {
  let handle: Handle
  /// Sessions, each of which keeps one realm across turns.
  public var session: Sessions { Sessions(handle: handle) }

  /// Runs a fresh module. It returns the run, or throws `RunError` with the output before a stop.
  public func exec(_ source: String, _ options: Exec = Exec()) async throws -> Run {
    try await Scoped(handle: handle).exec(source, options)
  }

  /// Starts a manual cell, which runs until its first stop.
  public func spawn(_ source: String, _ options: SpawnOptions = SpawnOptions()) throws -> Cell {
    try handle.spawn(source, options: options.json)
  }

  /// Restores a clean wait with matching grants and workspace, without repeating its events.
  public func restore(checkpoint: [UInt8], replies: [Reply] = []) throws -> Cell {
    try handle.restore(checkpoint, language: "js", replies: replies)
  }

  /// Restores a cell's snapshot. Outstanding calls stay pending and never run again. The limits
  /// choose the heap size and narrow the saved budget within the runtime's ceilings.
  public func restore(
    _ snapshot: [UInt8], memoryBytes: UInt64? = nil, maxChecks: UInt64? = nil, slice: UInt64? = nil
  ) throws -> Cell {
    var job: OpaquePointer?
    let options = restoreOptions(memoryBytes: memoryBytes, maxChecks: maxChecks, slice: slice)
    let status = Core.with(snapshot) { bytes in
      Core.with(options) { zembed_runtime_restore(handle.raw, bytes, $0, &job) }
    }
    try handle.checkRestore(status)
    return Cell(job: job!, handle: handle)
  }
}

/// A cell the host settles call by call, or drives with `next`.
public final class Cell: @unchecked Sendable {
  let job: OpaquePointer
  let handle: Handle
  private let lock = NSLock()
  private var slots = CallSlots()

  init(job: OpaquePointer, handle: Handle) {
    self.job = job
    self.handle = handle
  }

  deinit { zembed_job_release(job) }

  /// The core's state: the last `next` pass with the events it gathered, or the stop after a
  /// settlement.
  public var state: State {
    lock.withLock {
      let bytes = try? Core.buffer { zembed_job_delta(job, $0) }
      guard let bytes, let json = Json(parsing: Data(bytes)) else {
        return State(.null, slots: CallSlots())
      }
      if json["removed"] == nil { slots = CallSlots() }
      return State(json, slots: slots)
    }
  }

  /// Settles one call with a JSON value. A timer needs only its id.
  @discardableResult
  public func resolve(_ id: UInt32, _ value: Json = .null, now: Double? = nil) throws -> State {
    try Core.check(Core.with(value.text) { zembed_job_resolve(job, id, $0, now ?? .nan) }, cell: true)
    return state
  }

  /// Rejects one call with a message the guest reads.
  @discardableResult
  public func reject(_ id: UInt32, _ message: String, now: Double? = nil) throws -> State {
    try Core.check(Core.with(message) { zembed_job_reject(job, id, $0, now ?? .nan) }, cell: true)
    return state
  }

  /// Continues a paused cell to its next stop.
  @discardableResult
  public func proceed() throws -> State {
    try Core.check(zembed_job_proceed(job), cell: true)
    return state
  }

  /// Copies a wait from `next`, including accumulated results and unread answers.
  /// Authenticate the bytes before restoring them.
  public func checkpoint() throws -> [UInt8] {
    try Core.buffer(cell: true) { zembed_job_checkpoint(job, $0) }
  }

  /// The cell's snapshot at a pause or wait. Throws `busy` while the host still runs one of
  /// its calls.
  public func snapshot() throws -> [UInt8] {
    try Core.buffer(cell: true) { zembed_job_snapshot(job, $0) }
  }

  /// Moves out the answers a deterministic cell recorded.
  public func takeAnswers() throws -> [Answer] {
    let json = Json(parsing: Data(try Core.buffer(cell: true) { zembed_job_answers(job, $0) })) ?? .null
    return (json.array ?? []).map { Answer($0) }
  }

  /// Runs the runtime's tools and timers until only the host's calls remain, then returns the
  /// state, or nil once the cell ends. Settle at least one call before the next `next`.
  public func next() async throws -> State? {
    if result() != nil { return nil }
    switch try await Driver.run(job, handle: handle, onEvent: nil) {
    case .idle: return state
    case .done: return nil
    }
  }

  /// The outcome once `next` returns nil, as `exec` returns it. Every later call returns it
  /// again.
  public func result() -> Result<Run, RunError>? {
    guard let bytes = try? Core.buffer({ zembed_job_result(job, $0) }) else { return nil }
    return RunError.result(Json(parsing: Data(bytes)) ?? .null)
  }
}

/// The session's host stays fixed for its life.
public struct SessionOptions: Sendable {
  public var context: Json? = nil
  public var bytes: [String: [UInt8]] = [:]
  /// Initial entries for `load`, in the order `Object.entries` lists them.
  public var stored: JsonObject = [:]
  /// JSON the guest reads as `ALL_TOOLS`.
  public var allTools: Json? = nil
  /// The heap and the per-turn ceilings that each turn's options can only lower.
  public var memoryBytes: UInt64? = nil
  public var maxChecks: UInt64? = nil
  public var slice: UInt64? = nil
  /// Room for `store` writes across all turns. Defaults to 1 MiB.
  public var storageBytes: UInt32? = nil

  public init(
    context: Json? = nil, bytes: [String: [UInt8]] = [:], stored: JsonObject = [:], allTools: Json? = nil,
    memoryBytes: UInt64? = nil, maxChecks: UInt64? = nil, slice: UInt64? = nil, storageBytes: UInt32? = nil
  ) {
    self.context = context
    self.bytes = bytes
    self.stored = stored
    self.allTools = allTools
    self.memoryBytes = memoryBytes
    self.maxChecks = maxChecks
    self.slice = slice
    self.storageBytes = storageBytes
  }

  var json: Json {
    var limits: JsonObject = [:]
    if let memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
    if let maxChecks { limits["maxChecks"] = .number(Double(maxChecks)) }
    if let slice { limits["slice"] = .number(Double(slice)) }
    var fields: JsonObject = ["bytes": handles(bytes), "limits": .object(limits), "stored": .object(stored)]
    if let storageBytes { fields["storageBytes"] = .number(Double(storageBytes)) }
    if let allTools { fields["allTools"] = allTools }
    if let context { fields["context"] = context }
    return .object(fields)
  }
}

/// Options of one session turn.
public struct TurnOptions: Sendable {
  public var typescript: Bool? = nil
  /// Automatic turns may narrow the available tools. Include `js` to run the turn.
  public var tools: [String]? = nil
  public var maxChecks: UInt64? = nil
  public var slice: UInt64? = nil
  public var onEvent: (@Sendable (Event) -> Void)? = nil

  public init(
    typescript: Bool? = nil, tools: [String]? = nil, maxChecks: UInt64? = nil, slice: UInt64? = nil,
    onEvent: (@Sendable (Event) -> Void)? = nil
  ) {
    self.typescript = typescript
    self.tools = tools
    self.maxChecks = maxChecks
    self.slice = slice
    self.onEvent = onEvent
  }

  var json: Json {
    var limits: JsonObject = [:]
    if let maxChecks { limits["maxChecks"] = .number(Double(maxChecks)) }
    if let slice { limits["slice"] = .number(Double(slice)) }
    var fields: JsonObject = ["limits": .object(limits)]
    if let typescript { fields["typescript"] = .bool(typescript) }
    if let tools { fields["tools"] = .array(tools.map { .string($0) }) }
    return .object(fields)
  }
}

/// Restore options in the core's form.
func restoreOptions(memoryBytes: UInt64?, maxChecks: UInt64?, slice: UInt64?) -> String {
  var limits: JsonObject = [:]
  if let memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
  if let maxChecks { limits["maxChecks"] = .number(Double(maxChecks)) }
  if let slice { limits["slice"] = .number(Double(slice)) }
  return Json.object(["limits": .object(limits)]).text
}

/// Creates and restores sessions.
public struct Sessions: Sendable {
  let handle: Handle

  public func create(_ options: SessionOptions = SessionOptions()) throws -> Session {
    var raw: OpaquePointer?
    let status = Core.with(options.json.text) { zembed_session_create(handle.raw, $0, &raw) }
    try Core.check(status, cell: true)
    return Session(raw: raw!, handle: handle)
  }

  /// Restores a session under this runtime's grants. Outstanding calls never run again.
  public func restore(
    _ snapshot: [UInt8], memoryBytes: UInt64? = nil, maxChecks: UInt64? = nil, slice: UInt64? = nil
  ) throws -> Session {
    var raw: OpaquePointer?
    let options = restoreOptions(memoryBytes: memoryBytes, maxChecks: maxChecks, slice: slice)
    let status = Core.with(snapshot) { bytes in
      Core.with(options) { zembed_session_restore(handle.raw, bytes, $0, &raw) }
    }
    try handle.checkRestore(status)
    return Session(raw: raw!, handle: handle)
  }
}

/// One realm across turns.
public final class Session: @unchecked Sendable {
  let raw: OpaquePointer
  let handle: Handle
  private let lock = NSLock()
  private var listeners: [(UUID, EventKind, @Sendable (Event) -> Void)] = []

  init(raw: OpaquePointer, handle: Handle) {
    self.raw = raw
    self.handle = handle
  }

  deinit { zembed_session_release(raw) }

  /// Drives one turn. A thrown guest exception leaves the session usable.
  public func exec(_ source: String, _ options: TurnOptions = TurnOptions()) async throws -> Run {
    var job: OpaquePointer?
    let status = Core.with(source) { text in
      Core.with(options.json.text) { zembed_session_exec(raw, text, $0, &job) }
    }
    try Core.check(status, cell: true)
    let own = options.onEvent
    return try await Driver.finish(job!, handle: handle) { [self] event in
      notify(event)
      own?(event)
    }
  }

  /// Starts a manual turn, which borrows the session until the next turn.
  public func spawn(_ source: String, _ options: TurnOptions = TurnOptions()) throws -> Cell {
    var job: OpaquePointer?
    let status = Core.with(source) { text in
      Core.with(options.json.text) { zembed_session_spawn(raw, text, $0, &job) }
    }
    try Core.check(status, cell: true)
    return Cell(job: job!, handle: handle)
  }

  /// Claims the unfinished manual turn of a restored session, or returns nil.
  public func current() throws -> Cell? {
    var job: OpaquePointer?
    let status = zembed_session_current(raw, &job)
    if hostError(status, cell: true) == .notPaused { return nil }
    try Core.check(status, cell: true)
    return Cell(job: job!, handle: handle)
  }

  /// Observes events of one kind on every automatic turn, before the turn's own `onEvent`.
  /// The listener stays until the subscription or the session goes.
  public func on(_ kind: EventKind, _ listener: @escaping @Sendable (Event) -> Void) -> Subscription {
    let id = UUID()
    lock.withLock { listeners.append((id, kind, listener)) }
    return Subscription { [weak self] in
      guard let self else { return }
      self.lock.withLock { self.listeners.removeAll { $0.0 == id } }
    }
  }

  func notify(_ event: Event) {
    for (_, kind, listener) in lock.withLock({ listeners }) where kind.matches(event) { listener(event) }
  }

  /// The session's snapshot when idle or at a manual turn's stop.
  public func snapshot() throws -> [UInt8] {
    try Core.buffer(cell: true) { zembed_session_snapshot(raw, $0) }
  }
}

/// The kinds of event a session listener selects, with the TypeScript SDK's names.
public enum EventKind: String, Sendable {
  case tool, timer, text, image, audio, store
  case timerCleared = "timer-cleared"
  case message, log, notice, yield
  /// Every event, in order.
  case all

  func matches(_ event: Event) -> Bool {
    switch (self, event) {
    case (.all, _): return true
    case (.tool, .call(.tool)), (.timer, .call(.timer)), (.text, .output(.text)), (.image, .output(.image)),
      (.audio, .output(.audio)), (.store, .store), (.timerCleared, .timerCleared), (.message, .message),
      (.log, .log), (.notice, .notice), (.yield, .yield):
      return true
    default: return false
    }
  }
}

/// Cancels a session listener.
public final class Subscription: Sendable {
  let cancel: @Sendable () -> Void
  init(_ cancel: @escaping @Sendable () -> Void) { self.cancel = cancel }
  deinit { cancel() }
}

/// Setup images: the linked realm after trusted setup scripts ran once.
public enum Images {
  /// Runs the scripts once, in order, as sloppy-mode global code, and returns the image every
  /// cell of a runtime can restore. `memoryBytes` sizes the setup heap, at least 2 MiB and 64
  /// MiB by default. Throws `imageSetup` when a script throws, reads the clock or
  /// `Math.random`, or leaves a job.
  public static func build(_ scripts: [String], memoryBytes: UInt64? = nil) throws -> [UInt8] {
    var out = zembed_buf(ptr: nil, len: 0)
    var fields: JsonObject = ["scripts": .array(scripts.map { .string($0) })]
    if let memoryBytes { fields["memoryBytes"] = .number(Double(memoryBytes)) }
    let options = Json.object(fields).text
    let status = Core.with(options) { zembed_images_build($0, &out) }
    let bytes = Core.take(out)
    if status == 0 { return bytes }
    if status == 2 { throw HostError.imageSetup(String(decoding: bytes, as: UTF8.self)) }
    try Core.check(status)
    return bytes
  }

  /// Accepts an image that `build` wrote for this build's realm and library. Throws
  /// `invalidImage` for another build's image and for damaged bytes.
  public static func validate(_ image: [UInt8]) throws {
    try Core.check(Core.with(image) { zembed_images_check($0) })
  }
}
