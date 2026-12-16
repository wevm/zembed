// Recover a guarded edit after another owner appends to the same file.
import Zembed

let store = try Store.memory()
let sandbox = try Sandbox.create(Create(store: store, files: [("/work/log", Array("A".utf8))]))
let file = try sandbox.fs.readText("log").file
let request = EditRequest(stream: "review", sequence: 1)
let first = try sandbox.fs.edit(file, oldText: "A", newText: "B", request: request)

let next = try Sandbox.restore(Create(store: store))
do {
  _ = try sandbox.fs.readText("log")
  preconditionFailure("the old owner still reads")
} catch HostError.ownershipLost {}
try next.fs.appendFile("log", "C")
let retry = try next.fs.edit(file, oldText: "A", newText: "B", request: request)
precondition(retry == first)
let log = try next.fs.readFile("log")
precondition(log == Array("BC".utf8))
print(first.rawValue) // committed
