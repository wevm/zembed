// Run JavaScript with one granted price lookup.
import Zembed

let sandbox = try await Sandbox.with(tool("market").action("price") { _, _ in 21 })
let view = try sandbox.scope(Scope(tools: ["js", "market"]))

// The last expression is the answer. A guest exception or denial throws a RunError.
let run = try await view.js.exec(
  """
  const n: number = await tools.market.price();
  const child = await tools.js.exec(`2 * ${n}`, {tools: ['js']});
  child.value
  """,
  Exec(fuel: 100_000))
precondition(run.value == 42)
print(run.value!)

view.revoke()
do {
  _ = try await view.fs.readText("price")
  fatalError("expected a closed view")
} catch HostError.closed {}
