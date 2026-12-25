// Recover a guarded edit after another owner appends to the same file.
import Zembed

let store = try Store.memory()
let runtime = try await Runtime.create(Create(store: store, files: [("/work/log", Array("A".utf8))]))
let file = try await runtime.fs.readText("log").file
let request = EditRequest(stream: "review", sequence: 1)
let first = try await runtime.fs.edit(file, oldText: "A", newText: "B", request: request)

let next = try await Runtime.restore(Create(store: store))
do {
  _ = try await runtime.fs.readText("log")
  preconditionFailure("the old owner still reads")
} catch HostError.ownershipLost {}
try await next.fs.appendFile("log", "C")
let retry = try await next.fs.edit(file, oldText: "A", newText: "B", request: request)
precondition(retry == first)
let log = try await next.fs.readFile("log")
precondition(log == Array("BC".utf8))
print(first) // committed
