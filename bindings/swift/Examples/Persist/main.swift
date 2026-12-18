// Keep shell and Python edits in a store, and read them from a new owner's JavaScript.
import Zembed

let store = try Store.memory()
let tools = [javascript(), sh(), python(), fs()]
let sandbox = try await Sandbox.create(
  Create(store: store, tools: tools))
// Shell and Python write a build number on the stored files.
_ = try await sandbox.sh.exec("printf 120 > build")
_ = try await sandbox.py.exec("""
  n = int(open('build').read())
  open('build', 'w').write(str(n + 8))
  """)

// Each script committed its edits, so a new owner needs no checkpoint.
let next = try await Sandbox.restore(
  Create(store: store, tools: tools))
let run = try await next.js.exec(
  "text(await tools.fs.readFile('build', 'utf8'))")
guard case .text(let build) = run.output.first else {
  preconditionFailure("no text")
}
precondition(build == "128")
print(build) // 128
