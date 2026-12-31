import CZembed
import Foundation

/// One call of a custom action. The view carries the caller's grants and expires when the
/// action returns.
public struct Invocation: Sendable {
  /// The caller's grants, through which the action can read files or start a nested run.
  public let runtime: View
  /// The call's id within its cell.
  public let id: UInt32
  /// The qualified `tool.action` name.
  public let name: String
  /// True when the guest passed no argument.
  public let omitted: Bool
  /// The stable operation ID: the run's id, the call number of each enclosing call from the
  /// root, then this call's number, joined by `/`. A replay, a restored checkpoint and a takeover
  /// issue the same ID, so an effect keyed by it runs once. Empty for a direct host call.
  public let operationId: String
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
  /// A setup image from `Images.build`, which every cell restores.
  public var image: [UInt8]? = nil
  /// Ceilings for manual cells and sessions, which their own options can only lower.
  public var memoryBytes: UInt64? = nil
  public var maxChecks: UInt64? = nil
  public var slice: UInt64? = nil
  /// The most room for new `store` writes, in bytes.
  public var storageBytes: UInt32? = nil
  /// Intl locale files beyond English, or `Locales.builtin` for every locale the core embeds.
  /// A locale without a file formats in English.
  public var locales: Locales = [:]

  public init(
    typescript: Bool = true, lib: [Library] = [], image: [UInt8]? = nil, memoryBytes: UInt64? = nil,
    maxChecks: UInt64? = nil, slice: UInt64? = nil, storageBytes: UInt32? = nil,
    locales: Locales = [:]
  ) {
    self.typescript = typescript
    self.lib = lib
    self.image = image
    self.memoryBytes = memoryBytes
    self.maxChecks = maxChecks
    self.slice = slice
    self.storageBytes = storageBytes
    self.locales = locales
  }
}

/// Intl locale files for a JavaScript tool: files keyed by the tag each file's header names
/// (`src/intl/data/<tag>.zint`), written as a dictionary literal, or every locale the native core
/// embeds. Creation throws `HostError.invalidLocale` for a damaged file, a file of another tag or
/// a repeated tag. Snapshots bind each tag and SHA-256, so a restore with other, missing or extra
/// files throws `HostError.staleSnapshot` with the refusal, such as `locale fr extra`.
public struct Locales: Sendable, Equatable, ExpressibleByDictionaryLiteral {
  /// The supplied files by tag, empty for `Locales.builtin`.
  public let files: [String: [UInt8]]
  /// Whether these are the core's embedded locales.
  public let isBuiltin: Bool

  /// Every locale the native core embeds, all 59 files of `src/intl/data`. The core reads them
  /// in place, with no copy across the boundary and no SHA-256 at creation, and binds each tag
  /// and SHA-256 into snapshots as supplying the same files does. A snapshot taken with them
  /// restores in a TypeScript runtime given those 59 files, which the Wasm core needs, since it
  /// embeds English alone.
  public static let builtin: Locales = Locales(files: [:], isBuiltin: true)

  /// Locale files keyed by tag.
  public init(_ files: [String: [UInt8]]) {
    self.init(files: files, isBuiltin: false)
  }

  public init(dictionaryLiteral elements: (String, [UInt8])...) {
    self.init(files: Dictionary(elements, uniquingKeysWith: { _, last in last }), isBuiltin: false)
  }

  init(files: [String: [UInt8]], isBuiltin: Bool) {
    self.files = files
    self.isBuiltin = isBuiltin
  }
}

struct ActionSpec: Sendable {
  var name: String
  var description: String = ""
  var schema: String? = nil
  var handler: ActionHandler? = nil
  var sync: SyncHandler? = nil
}

/// A tool a runtime registers: JavaScript, files, the shell, Python, the network, search or
/// custom actions.
public struct Tool: Sendable {
  enum Kind: Sendable {
    case javascript(JavaScriptOptions)
    case fs(root: String?, backend: (any Backend)?, mounts: [(path: String, backend: any Backend)])
    case sh
    case py
    case network(Transport)
    case search
    case custom(name: String, actions: [ActionSpec])
  }

  var kind: Kind

  /// Adds an action that guests await. `schema` is JSON Schema text, whose key order the
  /// declarations keep. The handler runs concurrently with other actions. Creation throws
  /// `unsupported` for a tool without actions, schema text that is not JSON and a tool that
  /// mixes sync actions.
  public func action(
    _ name: String, description: String = "", schema: String? = nil, _ handler: @escaping ActionHandler
  ) -> Tool {
    adding(ActionSpec(name: name, description: description, schema: schema, handler: handler))
  }

  /// Adds an action whose input decodes into `T` first. A mismatch rejects the guest's call with
  /// `Invalid input: ...` before the handler runs.
  public func action<T: Decodable & Sendable>(
    _ name: String, description: String = "", schema: String? = nil,
    _ handler: @escaping @Sendable (Invocation, T) async throws -> Json
  ) -> Tool {
    action(name, description: description, schema: schema) { call, input in
      try await handler(call, try decode(input))
    }
  }

  /// Adds an action that guests call without `await`. Guests need a web or Node image.
  public func syncAction(
    _ name: String, description: String = "", schema: String? = nil, _ handler: @escaping SyncHandler
  ) -> Tool {
    adding(ActionSpec(name: name, description: description, schema: schema, sync: handler))
  }

  /// Adds a synchronous action whose input decodes into `T`, as `action` decodes it.
  public func syncAction<T: Decodable & Sendable>(
    _ name: String, description: String = "", schema: String? = nil,
    _ handler: @escaping @Sendable (T) throws -> Json
  ) -> Tool {
    syncAction(name, description: description, schema: schema) { input in try handler(try decode(input)) }
  }

  private func adding(_ spec: ActionSpec) -> Tool {
    guard case .custom(let tool, var actions) = kind else { return self }
    actions.append(spec)
    return Tool(kind: .custom(name: tool, actions: actions))
  }

  var json: Json {
    switch kind {
    case .javascript(let options):
      var fields: JsonObject = [
        "type": "javascript", "typescript": .bool(options.typescript),
        "lib": .array(options.lib.map { .string($0.rawValue) }),
      ]
      if let image = options.image { fields["image"] = .string(Base64.encode(image)) }
      var limits: JsonObject = [:]
      if let memoryBytes = options.memoryBytes { limits["memoryBytes"] = .number(Double(memoryBytes)) }
      if let maxChecks = options.maxChecks { limits["maxChecks"] = .number(Double(maxChecks)) }
      if let slice = options.slice { limits["slice"] = .number(Double(slice)) }
      fields["limits"] = .object(limits)
      if let storageBytes = options.storageBytes { fields["storageBytes"] = .number(Double(storageBytes)) }
      if options.locales.isBuiltin {
        // The core reads a lone entry tagged `*` as its built-in locales.
        fields["locales"] = .array([.object(["tag": .string("*"), "data": .string("")])])
      } else if !options.locales.files.isEmpty {
        let files = options.locales.files
        fields["locales"] = .array(
          files.keys.sorted().map { tag -> Json in
            .object(["tag": .string(tag), "data": .string(Base64.encode(files[tag]!))])
          })
      }
      return .object(fields)
    case .fs(let root, let backend, let mounts):
      let given = backend.map { [$0] } ?? mounts.map(\.backend)
      // A backend without its change calls is read-only, and the runtime keeps its edits.
      let readOnly = given.indices.filter { given[$0].isReadOnly && given[$0].live == nil }
      // A live mount's worker answers only the claim's calls. Each takes four binding parts.
      let live = given.indices.compactMap { place in given[place].live.map { (place, $0) } }
      var fields: JsonObject = [
        "type": "fs", "backend": .bool(backend != nil),
        "mounts": .array(mounts.map { .string($0.path) }),
        "readOnly": .array(readOnly.map { .number(Double($0)) }),
        "live": .array(live.map { .number(Double($0.0)) }),
        "liveBindings": .array(
          live.flatMap { entry -> [Json] in
            // Four empty parts name a mount without a binding.
            guard let b = entry.1.binding else { return Array(repeating: Json.string(""), count: 4) }
            return [b.tenant, b.provider, b.workspace, b.incarnation].map { Json.string($0) }
          }),
        "liveBytes": .array(live.map { .number(Double($0.1.maxBytes)) }),
        // The core serves each repository itself, and the host only fetches for it.
        "github": .array(
          given.indices.compactMap { place in
            guard let found = given[place].repository else { return nil }
            var entry: JsonObject = [
              "place": .number(Double(place)), "owner": .string(found.owner), "repo": .string(found.repo),
              "ref": .string(found.ref), "preload": .array(found.preload.map { .string($0) }),
              "history": .number(Double(found.history)),
            ]
            if let token = found.token { entry["token"] = .string(token) }
            return .object(entry)
          }),
      ]
      if let root { fields["root"] = .string(root) }
      return .object(fields)
    case .sh: return ["type": "sh"]
    case .py: return ["type": "py"]
    case .network: return ["type": "network"]
    case .search: return ["type": "search"]
    case .custom(let name, let actions):
      return [
        "type": "tool", "name": .string(name),
        "actions": .array(
          actions.map { action in
            var fields: JsonObject = ["name": .string(action.name), "description": .string(action.description)]
            if let schema = action.schema { fields["schema"] = .string(schema) }
            if action.sync != nil { fields["sync"] = true }
            return .object(fields)
          }),
      ]
    }
  }
}

extension Library {
  /// Whether this build links the library, as the core's image reports it. The xcframework
  /// links the libraries `blood/tools/host.sh swift` builds.
  public var linked: Bool {
    guard let bytes = try? Core.buffer({ zembed_libraries($0) }),
      case .array(let names) = Json(parsing: Data(bytes))
    else { return false }
    return names.contains(.string(rawValue))
  }
}

/// The JavaScript tool, which runs guest code.
public func javascript(_ options: JavaScriptOptions = JavaScriptOptions()) -> Tool {
  Tool(kind: .javascript(options))
}

/// Private files, which guests reach as `tools.fs`. A `backend` replaces the private tree and
/// appears at `root`, `/work` by default. Each of `mounts` shows a backend at its own absolute path beside the private
/// `/work` tree: a path reaches its longest whole-segment match, a rename across mounts throws
/// `HostError.crossDevice`, and removing or moving a mount point `HostError.busy`. Creation
/// rejects `mounts` with `backend`, and a store with a writable mount.
public func fs(root: String? = nil, backend: (any Backend)? = nil, mounts: [String: any Backend] = [:]) -> Tool {
  let ordered = mounts.keys.sorted().map { (path: $0, backend: mounts[$0]!) }
  return Tool(kind: .fs(root: root, backend: backend, mounts: ordered))
}

/// The shell, which runs scripts on the private files. A script runs `python3` with `python()`,
/// calls a custom tool by its name, as `market.price ACME`, and fetches with `curl` under a
/// network tool. With a store, a script's edits commit in one swap before its result or wait
/// reaches the host.
public func sh() -> Tool {
  Tool(kind: .sh)
}

/// Python, which runs sources on the private files and serves guests as `tools.py.exec`. A
/// source calls a custom tool as `tools.market.price("ACME")` and fetches with `urllib.request`
/// under a network tool.
/// With a store, a source's edits commit as the shell's do.
public func python() -> Tool {
  Tool(kind: .py)
}

/// Guest `search`, which ranks the custom tool actions of a run's view for a query, as OpenCode's
/// Code Mode searches its catalog. A harness can declare a few tools to its model and let scripts
/// find the rest. A custom tool named `search` beside it throws `HostError.unsupported`.
public func search() -> Tool {
  Tool(kind: .search)
}

/// Guest requests through `transport`, from JavaScript's `fetch`, the shell's `curl` and Python's
/// `urllib.request`, checked against the runtime's `net` grant at every hop.
public func network(_ transport: @escaping Transport) -> Tool {
  Tool(kind: .network(transport))
}

/// A custom tool. Add its actions with `action` and `syncAction`.
public func tool(_ name: String) -> Tool {
  Tool(kind: .custom(name: name, actions: []))
}

// Reads a guest's argument into `T`, or rejects the call as Rust's serde parse does.
func decode<T: Decodable>(_ input: Json) throws -> T {
  do {
    return try JSONDecoder().decode(T.self, from: Data(input.text.utf8))
  } catch {
    throw ToolError("Invalid input: \(error)")
  }
}

enum Base64 {
  static func encode(_ bytes: [UInt8]) -> String {
    Data(bytes).base64EncodedString()
  }
}


extension Create {
  /// Whether a mount is a GitHub repository, which an async create prepares.
  var repositories: Bool {
    tools.contains { tool in
      guard case .fs(_, let backend, let mounts) = tool.kind else { return false }
      return (backend.map { [$0] } ?? mounts.map(\.backend)).contains { $0.repository != nil }
    }
  }
}
