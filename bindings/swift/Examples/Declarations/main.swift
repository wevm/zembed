// Declare a sandbox's tools in TypeScript for a model or a host's type checker.
import Zembed

let sandbox = try await Sandbox.createLite(
  Create(tools: [
    tool("market").action(
      "quote", description: "Returns the price of `units` units in cents.",
      schema: #"{"type":"object","properties":{"units":{"type":"integer"}},"required":["units"]}"#
    ) { _, _ in 42 }
  ]))

// Each action's schema becomes its input type, and its description a doc comment.
print(try sandbox.declarations(), terminator: "")
