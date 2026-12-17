/// Text, an image or audio a guest emits.
public enum Output: Sendable, Equatable {
  case text(String)
  case image(dataUrl: String, detail: String)
  case audio(dataUrl: String)

  init?(_ json: Json) {
    switch json["type"]?.string {
    case "text": self = .text(json["text"]?.string ?? "")
    case "image":
      self = .image(dataUrl: json["dataUrl"]?.string ?? "", detail: json["detail"]?.string ?? "auto")
    case "audio": self = .audio(dataUrl: json["dataUrl"]?.string ?? "")
    default: return nil
    }
  }
}

/// A `console` line.
public struct Log: Sendable, Equatable {
  public enum Level: String, Sendable { case debug, error, info, log, warn }
  public var level: Level
  public var text: String

  public init(level: Level, text: String) {
    self.level = level
    self.text = text
  }
}

/// A host call a cell makes: a tool action or a timer.
public enum Call: Sendable, Equatable {
  /// `operationId` is the stable operation ID: the run's id, the call number of each enclosing
  /// call from the root, then this call's number, joined by `/`. A replay, a restored checkpoint
  /// and a takeover issue the same ID. It is empty in recorded answers.
  case tool(id: UInt32, name: String, input: Json, omitted: Bool, operationId: String = "")
  case timer(id: UInt32, delayMs: UInt32)
  /// A run of clock reads in a deterministic cell's `Answer`, never a pending call or event.
  case clock

  /// The call's id within its cell, or 0 for a clock run.
  public var id: UInt32 {
    switch self {
    case .tool(let id, _, _, _, _), .timer(let id, _): id
    case .clock: 0
    }
  }

  init?(_ json: Json) {
    let id = UInt32(json["id"]?.number ?? 0)
    switch json["type"]?.string {
    case "timer": self = .timer(id: id, delayMs: UInt32(json["delayMs"]?.number ?? 0))
    case "clock": self = .clock
    case "tool":
      self = .tool(
        id: id, name: json["name"]?.string ?? "", input: json["input"] ?? .null,
        omitted: json["omitted"] == .bool(true), operationId: json["operationId"]?.string ?? "")
    default: return nil
    }
  }

  var json: Json {
    switch self {
    case .timer(let id, let delay):
      return ["type": "timer", "id": .number(Double(id)), "delayMs": .number(Double(delay))]
    case .tool(let id, let name, let input, let omitted, let operationId):
      var fields: JsonObject = ["type": "tool", "id": .number(Double(id)), "name": .string(name), "input": input]
      if omitted { fields["omitted"] = true }
      if !operationId.isEmpty { fields["operationId"] = .string(operationId) }
      return .object(fields)
    case .clock:
      return ["type": "clock"]
    }
  }
}

/// One entry of a cell's report, in emission order.
public enum Event: Sendable, Equatable {
  case call(Call)
  case output(Output)
  case store(key: String, value: Json)
  case timerCleared(UInt32)
  case message(name: String, data: Json)
  case log(Log)
  case notice(String)
  case yield

  init?(_ json: Json) {
    switch json["type"]?.string {
    case "tool", "timer": guard let call = Call(json) else { return nil }; self = .call(call)
    case "text", "image", "audio": guard let output = Output(json) else { return nil }; self = .output(output)
    case "store": self = .store(key: json["key"]?.string ?? "", value: json["value"] ?? .null)
    case "timer-cleared": self = .timerCleared(UInt32(json["id"]?.number ?? 0))
    case "message": self = .message(name: json["name"]?.string ?? "", data: json["data"] ?? .null)
    case "log":
      self = .log(Log(level: Log.Level(rawValue: json["level"]?.string ?? "") ?? .log, text: json["text"]?.string ?? ""))
    case "notice": self = .notice(json["text"]?.string ?? "")
    case "yield": self = .yield
    default: return nil
    }
  }

  static func list(_ json: Json?) -> [Event] {
    (json?.array ?? []).compactMap(Event.init)
  }
}

/// The resource that stopped a run.
public enum Limit: String, Sendable, Equatable {
  case fuel, memoryBytes, operations, outputBytes
}

/// A guest exception's text and stack.
public struct Failure: Sendable, Equatable {
  public var message: String
  public var stack: String?

  init(_ json: Json?) {
    message = json?["message"]?.string ?? ""
    stack = json?["stack"]?.string
  }
}

/// Where a cell stopped.
public enum Status: String, Sendable, Equatable {
  case waiting, paused, ok, failed, limited
}

/// A cell's state after a step. Events gather the reports since the last state.
public struct State: Sendable, Equatable {
  public var status: Status
  public var events: [Event]
  public var pending: [Call]
  public var value: Json?
  public var error: Failure?
  public var limit: Limit?

  init(_ json: Json) {
    status = Status(rawValue: json["status"]?.string ?? "") ?? .failed
    events = Event.list(json["events"])
    pending = (json["pending"]?.array ?? []).compactMap(Call.init)
    value = json["value"]
    error = json["error"].map { Failure($0) }
    limit = json["limit"]?.string.flatMap(Limit.init)
  }
}

/// A run that finished normally.
public struct Run: Sendable, Equatable {
  /// Text, images and audio in emission order.
  public var output: [Output]
  /// `console` lines in order.
  public var logs: [Log]
  /// Only this turn's writes, with the last value for each key. Empty outside sessions.
  public var stored: JsonObject
  /// The top-level `return` value, or else the last expression statement's.
  public var value: Json?
}

/// A run that did not finish normally. Every guest stop keeps the output emitted before it.
public enum RunError: Error, Sendable, Equatable {
  /// An uncaught guest exception or a syntax error.
  case failed(error: Failure, output: [Output], logs: [Log], stored: JsonObject)
  /// The guest called a tool outside its grants.
  case denied(tool: String, output: [Output], logs: [Log], stored: JsonObject)
  /// The run reached a resource ceiling.
  case limited(limit: Limit, output: [Output], logs: [Log], stored: JsonObject)
  /// Close, revocation or task cancellation stopped the run.
  case cancelled
  /// The host could not drive the run.
  case host(HostError)

  /// Splits the core's result into a run or its stop.
  static func result(_ json: Json) -> Result<Run, RunError> {
    let output = (json["output"]?.array ?? []).compactMap(Output.init)
    let logs = (json["logs"]?.array ?? []).map {
      Log(level: Log.Level(rawValue: $0["level"]?.string ?? "") ?? .log, text: $0["text"]?.string ?? "")
    }
    var stored: JsonObject = [:]
    if case .object(let fields) = json["stored"] ?? .null { stored = fields }
    switch json["status"]?.string {
    case "ok": return .success(Run(output: output, logs: logs, stored: stored, value: json["value"]))
    case "failed": return .failure(.failed(error: Failure(json["error"]), output: output, logs: logs, stored: stored))
    case "denied": return .failure(.denied(tool: json["tool"]?.string ?? "", output: output, logs: logs, stored: stored))
    case "limited":
      let limit = Limit(rawValue: json["limit"]?.string ?? "") ?? .fuel
      return .failure(.limited(limit: limit, output: output, logs: logs, stored: stored))
    default: return .failure(.cancelled)
    }
  }
}

/// One settled call of a deterministic cell, which `SpawnOptions.answers` replays. `json` is
/// the TypeScript SDK's form, so a harness can store answers from any SDK. The clock reads
/// between two other answers form one answer with the call `.clock`, whose value lists
/// `[milliseconds, count]` readings: whole milliseconds since the Unix epoch and the
/// consecutive reads that returned them.
public struct Answer: Sendable, Equatable {
  public var call: Call
  public var value: Json?
  public var message: String?
  public var now: Double?
  public var sync: Bool

  /// Reads an answer in its stored JSON form.
  public init(json: Json) throws {
    guard let call = Call(json["call"] ?? .null) else { throw HostError.invalidJson }
    self.init(call: call, json: json)
  }

  init(_ json: Json) {
    self.init(call: Call(json["call"] ?? .null) ?? .timer(id: 0, delayMs: 0), json: json)
  }

  private init(call: Call, json: Json) {
    self.call = call
    value = json["value"]
    message = json["message"]?.string
    now = json["now"]?.number
    sync = json["sync"] == .bool(true)
  }

  /// The answer's stored JSON form.
  public var json: Json {
    var fields: JsonObject = ["call": call.json]
    if let message { fields["message"] = .string(message) } else { fields["value"] = value ?? .null }
    if let now { fields["now"] = .number(now) }
    if sync { fields["sync"] = true }
    return .object(fields)
  }
}
