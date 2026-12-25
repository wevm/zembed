// Let the runtime run its own tools and answer only the calls the harness owns.
import Zembed

let runtime = try await Runtime.create(
  Create(tools: [javascript(), tool("weather").action("today") { _, _ in "sunny" }]))

// The runtime supplies `weather`, so `next` runs it. `approve` reaches the harness.
let cell = try runtime.js.spawn(
  """
  const sky = await tools.weather.today()
  const ok = await tools.approve({ plan: 'picnic', sky })
  text(ok ? 'picnic is on' : 'stay in')
  """)
while let state = try await cell.next() {
  for case .tool(let id, let name, let input, _, _) in state.pending {
    print(name, input)
    try cell.resolve(id, true)
  }
}
let run = try cell.result()!.get()
precondition(run.output == [.text("picnic is on")])
print(run.output)
