// Inspect a script before it runs, to run it here only when every command can.
import Zembed

let sandbox = try await Sandbox.create(
  Create(tools: [fs(), sh()], files: [("/work/app.log", Array("ok\nERROR disk\nok\nERROR net\n".utf8))]))

// No command runs. `deploy` is unknown here, so the whole script belongs elsewhere.
let report = try sandbox.sh.inspect("grep -c ERROR app.log && deploy --env prod")
precondition(report.commands.map(\.kind) == [.utility, .unknown])
print("runnable \(report.runnable)")
