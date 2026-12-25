// Resume a TypeScript module from a raw snapshot and supply its tool result.
import Zembed

let runtime = try await Runtime.create()
let cell = try runtime.js.spawn(
  """
  const n: number = await tools[ALL_TOOLS[0]]({path: 'src'});
  let total = 0; for (let i = 1; i <= n; i++) total += i; text(total)
  """,
  SpawnOptions(allTools: ["count"], slice: 1001))
let snapshot = try cell.snapshot()

let resumed = try runtime.js.restore(snapshot)
guard let call = resumed.state.pending.first else { fatalError("expected one pending call") }
var status = try resumed.resolve(call.id, 10_000).status
precondition(status == .paused)
for _ in 0..<64 where status == .paused { status = try resumed.proceed().status }
let state = resumed.state
precondition(state.status == .ok)
// The inclusive sum is 10,000 × 10,001 / 2, even across partial slices.
precondition(state.events == [.output(.text("50005000"))])
print(state.events)
