// Share an echo action and a fuel budget. A Node build adds a scoped environment.
import Zembed

let echo = tool("market").action("echo") { _, value in value }
let runtime = try await Runtime.create(Create(tools: [javascript(), echo]))
let session = try runtime.js.session.create()
let turn = try await session.exec("text(await tools.market.echo('hello'))", TurnOptions(maxChecks: 10))
precondition(turn.output == [.text("hello")])

// An xcframework built with `ZEMBED_IMAGE=node blood/tools/host.sh swift` links Node. A scope
// keeps only LABEL.
if let node = try? await Runtime.create(
  Create(tools: [javascript(JavaScriptOptions(lib: [.node])), echo], env: ["LABEL": "hello", "OTHER": "private"]))
{
  let view = try node.scope(Scope(permissions: Permissions(env: ["LABEL"])))
  let run = try await view.js.exec("text(await tools.market.echo(process.env.OTHER ?? process.env.LABEL))")
  precondition(run.output == [.text("hello")])
}
print(turn.output)
