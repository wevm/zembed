import Foundation

/// One call of a custom action. The view carries the caller's grants and expires when the
/// action returns.
public struct Invocation: Sendable {
  /// The caller's grants, through which the action can read files or start a nested run.
  public let sandbox: View
  /// The call's id within its cell.
  public let id: UInt32
  /// The qualified `tool.action` name.
  public let name: String
  /// True when the guest passed no argument.
  public let omitted: Bool
}

/// An action's handler: the invocation and the guest's argument in, a JSON value out. A thrown
/// error rejects the guest's promise with its description.
public typealias ActionHandler = @Sendable (Invocation, Json) async throws -> Json

/// A synchronous action's handler, which runs during the guest's step.
public typealias SyncHandler = @Sendable (Json) throws -> Json

/// A refusal an action or transport throws. The guest reads `message` as is, so it must hold no
/// private detail.
public struct ToolError: Error, Sendable, Equatable {
  public var message: String
  public init(_ message: String) { self.message = message }
}

/// One checked `fetch` hop. The transport never follows a redirect itself.
public struct Request: Sendable {
  /// An absolute `https` URL on a granted host.
  public let url: String
  /// A longer body rejects the request with `Limit`, so stop reading past it.
  public let maxBody: UInt64
}

/// A transport's reply to one hop.
public struct Response: Sendable {
  public var status: UInt16
  /// Followed only after a 301, 302, 303, 307 or 308.
  public var location: String
  public var body: [UInt8]

  public init(status: UInt16, location: String = "", body: [UInt8] = []) {
    self.status = status
    self.location = location
    self.body = body
  }
}

/// The only path from guest `fetch` to the network. Throw `ToolError` to refuse a hop.
public typealias Transport = @Sendable (Request) async throws -> Response

/// Options of the JavaScript tool.
public struct JavaScriptOptions: Sendable {
  /// Every run, cell and turn accepts erasable types unless its own `typescript` is false.
  public var typescript: Bool = true
  /// Libraries the guest needs. Creation throws `HostError.unsupported` for one the build lacks.
  public var lib: [Library] = []
  /// A runtime image from `Images.build`, which every cell restores.
  public var image: [UInt8]? = nil

  public init(typescript: Bool = true, lib: [Library] = [], image: [UInt8]? = nil) {
    self.typescript = typescript
    self.lib = lib
    self.image = image
  }
}

struct ActionSpec: Sendable {
  var name: String
  var description: String = ""
  var schema: String? = nil
  var handler: ActionHandler? = nil
  var sync: SyncHandler? = nil
}

/// A tool a sandbox registers: JavaScript, files, the shell, the network or custom actions.
public struct Tool: Sendable {
  enum Kind: Sendable {
    case javascript(JavaScriptOptions)
    case fs(root: String)
    case sh
    case network(Transport)
    case custom(name: String, actions: [ActionSpec], sync: Bool)
  }

  var kind: Kind

  /// Adds an action that guests await. `schema` is JSON Schema text, whose key order the
  /// declarations keep. The handler runs concurrently with other actions.
  public func action(
    _ name: String, description: String = "", schema: String? = nil, _ handler: @escaping ActionHandler
  ) -> Tool {
    guard case .custom(let tool, var actions, _) = kind else { return self }
    actions.append(ActionSpec(name: name, description: description, schema: schema, handler: handler))
    return Tool(kind: .custom(name: tool, actions: actions, sync: false))
  }

  /// Adds an action that guests call without `await`. Guests need a web or Node image.
  public func syncAction(
    _ name: String, description: String = "", schema: String? = nil, _ handler: @escaping SyncHandler
  ) -> Tool {
    guard case .custom(let tool, var actions, _) = kind else { return self }
    actions.append(ActionSpec(name: name, description: description, schema: schema, sync: handler))
    return Tool(kind: .custom(name: tool, actions: actions, sync: true))
  }

  var json: Json {
    switch kind {
    case .javascript(let options):
      var fields: [String: Json] = [
        "type": "javascript", "typescript": .bool(options.typescript),
        "lib": .array(options.lib.map { .string($0.rawValue) }),
      ]
      if let image = options.image { fields["image"] = .string(Base64.encode(image)) }
      return .object(fields)
    case .fs(let root): return ["type": "fs", "root": .string(root)]
    case .sh: return ["type": "sh"]
    case .network: return ["type": "network"]
    case .custom(let name, let actions, let sync):
      return [
        "type": "tool", "name": .string(name), "sync": .bool(sync),
        "actions": .array(
          actions.map { action in
            var fields: [String: Json] = ["name": .string(action.name), "description": .string(action.description)]
            if let schema = action.schema { fields["schema"] = .string(schema) }
            return .object(fields)
          }),
      ]
    }
  }
}

/// The JavaScript tool, which runs guest code.
public func javascript(_ options: JavaScriptOptions = JavaScriptOptions()) -> Tool {
  Tool(kind: .javascript(options))
}

/// Private files at `root`, which guests reach as `tools.fs`.
public func fs(root: String = "/work") -> Tool {
  Tool(kind: .fs(root: root))
}

/// The shell, which runs scripts on the private files.
public func sh() -> Tool {
  Tool(kind: .sh)
}

/// Guest `fetch` through `transport`, checked against the sandbox's `net` grant at every hop.
public func network(_ transport: @escaping Transport) -> Tool {
  Tool(kind: .network(transport))
}

/// A custom tool. Add its actions with `action` and `syncAction`.
public func tool(_ name: String) -> Tool {
  Tool(kind: .custom(name: name, actions: [], sync: false))
}

enum Base64 {
  static func encode(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString()
  }
}

