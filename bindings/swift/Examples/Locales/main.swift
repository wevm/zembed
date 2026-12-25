// Supply an Intl locale file to a runtime, and refuse a snapshot in a runtime without it.
import Foundation
import Zembed

// A snapshot binds the tag and SHA-256 of each locale file its runtime serves.
let file = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../../src/intl/data/de.zint")
let de = Array(try Data(contentsOf: file.standardized))
let german = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(locales: ["de": de]))]))
let snapshot = try german.js.spawn("text(await tools.price())").snapshot()

let plain = try await Runtime.create(Create(tools: [javascript()]))
do {
  _ = try plain.js.restore(snapshot)
  fatalError("expected a stale snapshot")
} catch HostError.staleSnapshot(let refusal) {
  precondition(refusal == "locale de missing")
  print(refusal)
}

// A native host names every embedded locale at once, which binds all 59 tags.
let builtin = try await Runtime.create(Create(tools: [javascript(JavaScriptOptions(locales: .builtin))]))
let everything = try builtin.js.spawn("text(await tools.price())").snapshot()
do {
  _ = try plain.js.restore(everything)
  fatalError("expected a stale snapshot")
} catch HostError.staleSnapshot(let refusal) {
  precondition(refusal == "locale ar missing")
  print(refusal)
}
