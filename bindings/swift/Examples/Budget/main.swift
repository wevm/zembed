// Stop a hung build script at the fuel of the cell that started it.
import Zembed

let sandbox = try await Sandbox.create(Create(tools: [javascript(), sh()]))

// Each script borrows half the fuel its cell holds, so the hung build stops at its loan
// and the cell keeps the rest for the lint.
let result = try await sandbox.js.exec(
  """
  const build = await tools.sh.exec('while :; do :; done').catch(e => e.message)
  const lint = await tools.sh.exec('echo clean')
  text(build + ' ' + lint.stdout)
  """,
  Exec(fuel: 2_000_000))
guard case .text(let text) = result.output.first else { fatalError("expected text") }
precondition(text == "Limit clean\n")
print(text, terminator: "")
