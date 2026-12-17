// Build a runtime image from a setup script and start every cell of a sandbox from it.
import Zembed

// Setup runs once. Each cell starts from its result.
let image = try Images.build(["globalThis.money = (cents) => '$' + (cents / 100).toFixed(2)"])

let sandbox = try await Sandbox.create(Create(tools: [javascript(JavaScriptOptions(image: image))]))
let cell = try sandbox.js.spawn("text(money(4200))")
let events = cell.state.events
guard events.count == 1, case .output(.text(let text)) = events[0] else { fatalError("expected one text") }
precondition(text == "$42.00")
print(text)
