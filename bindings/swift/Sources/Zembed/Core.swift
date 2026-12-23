import CZembed
import Foundation

// Calls into the C ABI. The core borrows each argument for one call and allocates each result,
// which these helpers copy and free.
enum Core {
  /// Throws a failed status's error. A cell call raises the cell's name from the contract.
  static func check(_ status: Int32, cell: Bool = false) throws {
    if let error = hostError(status, cell: cell) { throw error }
  }

  static func with<T>(_ text: String, _ body: (zembed_str) throws -> T) rethrows -> T {
    var copy = text
    return try copy.withUTF8 { bytes in
      try body(zembed_str(ptr: bytes.baseAddress, len: bytes.count))
    }
  }

  static func with<T>(_ data: [UInt8], _ body: (zembed_str) throws -> T) rethrows -> T {
    try data.withUnsafeBufferPointer { bytes in
      try body(zembed_str(ptr: bytes.baseAddress, len: bytes.count))
    }
  }

  /// Copies and frees a result buffer.
  static func take(_ buffer: zembed_buf) -> [UInt8] {
    defer { zembed_free(buffer) }
    guard let ptr = buffer.ptr else { return [] }
    return Array(UnsafeBufferPointer(start: ptr, count: buffer.len))
  }

  static func text(_ buffer: zembed_buf) -> String {
    String(decoding: take(buffer), as: UTF8.self)
  }

  static func json(_ buffer: zembed_buf) -> Json {
    Json(parsing: Data(take(buffer))) ?? .null
  }

  /// Runs a call that fills a buffer, then returns its bytes or throws its status.
  static func buffer(
    cell: Bool = false, _ call: (UnsafeMutablePointer<zembed_buf>) -> Int32
  ) throws -> [UInt8] {
    var out = zembed_buf(ptr: nil, len: 0)
    let status = call(&out)
    let bytes = take(out)
    try check(status, cell: cell)
    return bytes
  }
}
