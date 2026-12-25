// Count the errors in a log with a shell pipeline on the private files.
import Zembed

let runtime = try await Runtime.create(
  Create(tools: [sh()], files: [("/work/app.log", Array("ok\nERROR disk\nok\nERROR net\n".utf8))]))

// The shell and its utilities run in the runtime. No command reaches the host.
let result = try await runtime.sh.exec("grep ERROR app.log | sort > errors.txt; wc -l < errors.txt")
precondition(result.stdout == "2\n")
print(result.stdout, terminator: "")
