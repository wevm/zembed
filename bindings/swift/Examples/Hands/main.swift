// Send a command the runtime has to a hand, and keep the rest of the pipeline here.
import Zembed

let runtime = try await Runtime.create(Create(tools: [sh()]))
let script = try runtime.sh.spawn(
  "grep -r TODO src | wc -l", ScriptOptions(hostCommands: ["grep"]))

// A real harness runs `argv` on its hand.
while let state = try await script.next() {
  for case .tool(let id, _, let input, _, _) in state.pending {
    print(input.text)  // {"argv":["grep", …], …}
    _ = try script.resolve(id, [
      "status": 0, "stdout": "src/a.ts:TODO\nsrc/b.ts:TODO\n",
    ])
  }
}

let result = try script.result()!.get()
precondition(result.value?["stdout"]?.string == "2\n")
