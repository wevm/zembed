import Foundation

/// A JSON value, as guests and tools exchange it. Numbers are doubles, as in JavaScript.
public enum Json: Sendable, Equatable, Hashable {
  case null
  case bool(Bool)
  case number(Double)
  case string(String)
  case array([Json])
  case object([String: Json])

  /// Parses JSON text. Returns nil for text that is not JSON.
  public init?(parsing text: String) {
    self.init(parsing: Data(text.utf8))
  }

  /// Parses JSON bytes. Returns nil for bytes that are not JSON.
  public init?(parsing data: Data) {
    guard let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
    else { return nil }
    self.init(foundation: object)
  }

  init(foundation object: Any) {
    switch object {
    case is NSNull: self = .null
    case let number as NSNumber:
      // JSONSerialization reads `true` as a boolean NSNumber.
      if CFGetTypeID(number) == CFBooleanGetTypeID() {
        self = .bool(number.boolValue)
      } else {
        self = .number(number.doubleValue)
      }
    case let text as String: self = .string(text)
    case let items as [Any]: self = .array(items.map(Json.init(foundation:)))
    case let fields as [String: Any]: self = .object(fields.mapValues(Json.init(foundation:)))
    default: self = .null
    }
  }

  /// The value as JSON text, with integers written without a fraction.
  public var text: String {
    var out = ""
    write(to: &out)
    return out
  }

  func write(to out: inout String) {
    switch self {
    case .null: out += "null"
    case .bool(let value): out += value ? "true" : "false"
    case .number(let value):
      if value.isFinite, value == value.rounded(), abs(value) < 9_007_199_254_740_992 {
        out += String(Int64(value))
      } else if value.isFinite {
        out += "\(value)"
      } else {
        out += "null"
      }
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
      for (index, key) in fields.keys.sorted().enumerated() {
        if index != 0 { out += "," }
        Json.quote(key, into: &out)
        out += ":"
        fields[key]!.write(to: &out)
      }
      out += "}"
    }
  }

  static func quote(_ text: String, into out: inout String) {
    out += "\""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": out += "\\\""
      case "\\": out += "\\\\"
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
  public init(dictionaryLiteral elements: (String, Json)...) {
    self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
  }
}

extension Json: CustomStringConvertible {
  public var description: String { text }
}
