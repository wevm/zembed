import Foundation

/// A JSON value, as guests and tools exchange it. Numbers are doubles, as in JavaScript. Objects
/// keep their keys in insertion order, and `text` writes numbers as `Number.prototype.toString`,
/// so text from the core round-trips byte for byte as `JSON.stringify(JSON.parse(text))` would.
public enum Json: Sendable, Equatable, Hashable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([Json])
  case object(JsonObject)

  /// Parses JSON text. Returns nil for text that is not JSON.
  public init?(parsing text: String) {
    self.init(parsing: Data(text.utf8))
  }

  /// Parses JSON bytes. Returns nil for bytes that are not JSON. A repeated key keeps its first
  /// position and its last value, as `JSON.parse` does.
  public init?(parsing data: Data) {
    var parser = JsonParser(bytes: [UInt8](data))
    guard let value = parser.document() else { return nil }
    self = value
  }

  /// The value as JSON text, as `JSON.stringify` writes it.
  public var text: String {
    var out = ""
    write(to: &out)
    return out
  }

  func write(to out: inout String) {
    switch self {
    case .null: out += "null"
    case .bool(let value): out += value ? "true" : "false"
    case .number(let value): out += Json.format(value)
    case .string(let value): Json.quote(value, into: &out)
    case .array(let items):
      out += "["
      for (index, item) in items.enumerated() {
        if index != 0 { out += "," }
        item.write(to: &out)
      }
      out += "]"
    case .object(let fields):
      out += "{"
      for (index, field) in fields.enumerated() {
        if index != 0 { out += "," }
        Json.quote(field.key, into: &out)
        out += ":"
        field.value.write(to: &out)
      }
      out += "}"
    }
  }

  /// Writes a number as `Number.prototype.toString` does (ECMA-262 Number::toString), and a
  /// non-finite one as `null`, as `JSON.stringify` does. Swift's `description` supplies the
  /// shortest digits that round-trip, which the same section requires.
  static func format(_ value: Double) -> String {
    guard value.isFinite else { return "null" }
    if value == 0 { return "0" }
    var text = value.magnitude.description
    var exponent = 0
    if let mark = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
      exponent = Int(text[text.index(after: mark)...]) ?? 0
      text = String(text[..<mark])
    }
    let point = text.firstIndex(of: ".") ?? text.endIndex
    var digits = Array(text[..<point]) + Array(text[point...].dropFirst())
    // The value is digits × 10^(n − k) for k digits.
    var n = text.distance(from: text.startIndex, to: point) + exponent
    while digits.first == "0" {
      digits.removeFirst()
      n -= 1
    }
    while digits.last == "0" { digits.removeLast() }
    let k = digits.count
    let sign = value < 0 ? "-" : ""
    if k <= n, n <= 21 { return sign + String(digits) + String(repeating: "0", count: n - k) }
    if 0 < n, n <= 21 { return sign + String(digits[..<n]) + "." + String(digits[n...]) }
    if -6 < n, n <= 0 { return sign + "0." + String(repeating: "0", count: -n) + String(digits) }
    let power = n - 1
    let tail = k == 1 ? "" : "." + String(digits[1...])
    return sign + String(digits[0]) + tail + "e" + (power < 0 ? "-" : "+") + String(power.magnitude)
  }

  static func quote(_ text: String, into out: inout String) {
    out += "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
      case "\u{8}": out += "\\b"
      case "\u{c}": out += "\\f"
      case "\n": out += "\\n"
      case "\r": out += "\\r"
      case "\t": out += "\\t"
      case let c where c.value < 0x20: out += String(format: "\\u%04x", c.value)
      default: out.unicodeScalars.append(scalar)
      }
    }
    out += "\""
  }

  /// The field of an object, or nil.
  public subscript(key: String) -> Json? {
    if case .object(let fields) = self { return fields[key] }
    return nil
  }

  /// The string, or nil for another kind.
  public var string: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  /// The number, or nil for another kind.
  public var number: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  /// The array, or nil for another kind.
  public var array: [Json]? {
    if case .array(let items) = self { return items }
    return nil
  }

  /// The object, or nil for another kind.
  public var object: JsonObject? {
    if case .object(let fields) = self { return fields }
    return nil
  }
}

/// A JSON object's fields in insertion order, as a JavaScript object keeps string keys.
/// Equality compares the order too, since two orders write different text.
public struct JsonObject: Sendable, Hashable, Sequence, ExpressibleByDictionaryLiteral {
  /// The keys in insertion order.
  public private(set) var keys: [String] = []
  private var values: [String: Json] = [:]

  /// An empty object.
  public init() {}

  /// An object with `fields` in order. A repeated key keeps its first position and last value.
  public init<S: Sequence>(_ fields: S) where S.Element == (String, Json) {
    for (key, value) in fields { self[key] = value }
  }

  public init(dictionaryLiteral elements: (String, Json)...) {
    self.init(elements)
  }

  /// The number of fields.
  public var count: Int { keys.count }

  /// Whether the object has no fields.
  public var isEmpty: Bool { keys.isEmpty }

  /// The value for `key`. Setting a new key appends it, and setting nil removes it.
  public subscript(key: String) -> Json? {
    get { values[key] }
    set {
      if let newValue {
        if values.updateValue(newValue, forKey: key) == nil { keys.append(key) }
      } else if values.removeValue(forKey: key) != nil {
        keys.removeAll { $0 == key }
      }
    }
  }

  /// The fields in insertion order.
  public func makeIterator() -> AnyIterator<(key: String, value: Json)> {
    var index = 0
    return AnyIterator {
      guard index < keys.count else { return nil }
      defer { index += 1 }
      return (keys[index], values[keys[index]]!)
    }
  }

  public static func == (lhs: JsonObject, rhs: JsonObject) -> Bool {
    lhs.keys == rhs.keys && lhs.values == rhs.values
  }

  public func hash(into hasher: inout Hasher) {
    hasher.combine(keys)
    for key in keys { hasher.combine(values[key]) }
  }
}

/// A JSON reader that keeps object keys in order, as `JSON.parse` does.
struct JsonParser {
  let bytes: [UInt8]
  var at = 0

  /// Nesting deeper than this returns nil, as the core rejects such replies.
  static let depthLimit = 1024

  init(bytes: [UInt8]) {
    self.bytes = bytes
  }

  mutating func document() -> Json? {
    guard let value = value(depth: 0) else { return nil }
    space()
    return at == bytes.count ? value : nil
  }

  mutating func space() {
    while at < bytes.count, [0x20, 0x09, 0x0a, 0x0d].contains(bytes[at]) { at += 1 }
  }

  mutating func literal(_ word: String, _ value: Json) -> Json? {
    let expected = Array(word.utf8)
    guard bytes.count - at >= expected.count, Array(bytes[at..<at + expected.count]) == expected
    else { return nil }
    at += expected.count
    return value
  }

  mutating func value(depth: Int) -> Json? {
    guard depth < JsonParser.depthLimit else { return nil }
    space()
    guard at < bytes.count else { return nil }
    switch bytes[at] {
    case UInt8(ascii: "n"): return literal("null", .null)
    case UInt8(ascii: "t"): return literal("true", .bool(true))
    case UInt8(ascii: "f"): return literal("false", .bool(false))
    case UInt8(ascii: "\""): return string().map(Json.string)
    case UInt8(ascii: "["):
      at += 1
      var items: [Json] = []
      space()
      if at < bytes.count, bytes[at] == UInt8(ascii: "]") {
        at += 1
        return .array(items)
      }
      while true {
        guard let item = value(depth: depth + 1) else { return nil }
        items.append(item)
        space()
        guard at < bytes.count else { return nil }
        at += 1
        if bytes[at - 1] == UInt8(ascii: "]") { return .array(items) }
        guard bytes[at - 1] == UInt8(ascii: ",") else { return nil }
      }
    case UInt8(ascii: "{"):
      at += 1
      var fields = JsonObject()
      space()
      if at < bytes.count, bytes[at] == UInt8(ascii: "}") {
        at += 1
        return .object(fields)
      }
      while true {
        space()
        guard at < bytes.count, bytes[at] == UInt8(ascii: "\""), let key = string() else { return nil }
        space()
        guard at < bytes.count, bytes[at] == UInt8(ascii: ":") else { return nil }
        at += 1
        guard let item = value(depth: depth + 1) else { return nil }
        fields[key] = item
        space()
        guard at < bytes.count else { return nil }
        at += 1
        if bytes[at - 1] == UInt8(ascii: "}") { return .object(fields) }
        guard bytes[at - 1] == UInt8(ascii: ",") else { return nil }
      }
    default: return number()
    }
  }

  /// Reads a number in JSON's grammar. `Double` rounds it correctly, as `JSON.parse` does.
  mutating func number() -> Json? {
    let start = at
    func digits(_ parser: inout JsonParser) -> Int {
      let first = parser.at
      while parser.at < parser.bytes.count, (0x30...0x39).contains(parser.bytes[parser.at]) { parser.at += 1 }
      return parser.at - first
    }
    if at < bytes.count, bytes[at] == UInt8(ascii: "-") { at += 1 }
    let leading = at < bytes.count ? bytes[at] : 0
    let whole = digits(&self)
    guard whole > 0, leading != UInt8(ascii: "0") || whole == 1 else { return nil }
    if at < bytes.count, bytes[at] == UInt8(ascii: ".") {
      at += 1
      guard digits(&self) > 0 else { return nil }
    }
    if at < bytes.count, bytes[at] == UInt8(ascii: "e") || bytes[at] == UInt8(ascii: "E") {
      at += 1
      if at < bytes.count, bytes[at] == UInt8(ascii: "+") || bytes[at] == UInt8(ascii: "-") { at += 1 }
      guard digits(&self) > 0 else { return nil }
    }
    guard let value = Double(String(decoding: bytes[start..<at], as: UTF8.self)) else { return nil }
    return .number(value)
  }

  /// Reads a string at an opening quote. A lone surrogate escape becomes U+FFFD, since a Swift
  /// string holds only Unicode scalars.
  mutating func string() -> String? {
    at += 1
    var out: [UInt8] = []
    while at < bytes.count {
      let byte = bytes[at]
      at += 1
      switch byte {
      case UInt8(ascii: "\""): return String(decoding: out, as: UTF8.self)
      case UInt8(ascii: "\\"):
        guard at < bytes.count else { return nil }
        let escape = bytes[at]
        at += 1
        switch escape {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(escape)
        case UInt8(ascii: "b"): out.append(0x08)
        case UInt8(ascii: "f"): out.append(0x0c)
        case UInt8(ascii: "n"): out.append(0x0a)
        case UInt8(ascii: "r"): out.append(0x0d)
        case UInt8(ascii: "t"): out.append(0x09)
        case UInt8(ascii: "u"):
          guard var unit = hex() else { return nil }
          if (0xd800..<0xdc00).contains(unit), bytes.count - at >= 6, bytes[at] == UInt8(ascii: "\\"),
            bytes[at + 1] == UInt8(ascii: "u")
          {
            let mark = at
            at += 2
            if let low = hex(), (0xdc00..<0xe000).contains(low) {
              unit = 0x10000 + ((unit - 0xd800) << 10) + (low - 0xdc00)
            } else {
              at = mark
            }
          }
          out.append(contentsOf: Array(String(Unicode.Scalar(unit) ?? "\u{fffd}").utf8))
        default: return nil
        }
      case 0..<0x20: return nil
      default: out.append(byte)
      }
    }
    return nil
  }

  mutating func hex() -> UInt32? {
    guard bytes.count - at >= 4 else { return nil }
    var unit: UInt32 = 0
    for byte in bytes[at..<at + 4] {
      guard let digit = Character(Unicode.Scalar(byte)).hexDigitValue else { return nil }
      unit = unit << 4 | UInt32(digit)
    }
    at += 4
    return unit
  }
}

extension Json: ExpressibleByNilLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
  ExpressibleByFloatLiteral, ExpressibleByStringLiteral, ExpressibleByArrayLiteral,
  ExpressibleByDictionaryLiteral
{
  public init(nilLiteral: ()) { self = .null }
  public init(booleanLiteral value: Bool) { self = .bool(value) }
  public init(integerLiteral value: Int) { self = .number(Double(value)) }
  public init(floatLiteral value: Double) { self = .number(value) }
  public init(stringLiteral value: String) { self = .string(value) }
  public init(arrayLiteral elements: Json...) { self = .array(elements) }
  public init(dictionaryLiteral elements: (String, Json)...) { self = .object(JsonObject(elements)) }
}

extension Json: CustomStringConvertible {
  public var description: String { text }
}
