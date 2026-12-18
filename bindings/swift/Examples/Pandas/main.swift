// Answer an agent's pandas script from the harness, as a Hand on the host would.
import Zembed

let sandbox = try await Sandbox.create(
  Create(tools: [fs(), python()], files: [
    ("/work/sales.csv", Array("region,total\neast,5\nwest,7\neast,7\n".utf8))
  ]))
let report = try sandbox.py.spawn(
  """
  import pandas as pd
  sales = pd.read_csv('sales.csv')
  print(sales.groupby('region')['total'].sum())
  """)

// pandas is a C extension, so the cell yields the whole script before it runs.
let wait = try await report.next()
guard case .tool(let id, "py.command", let input, _, _)? = wait?.pending.first
else { fatalError("expected py.command") }
precondition(input["modules"] == ["pandas"])
_ = try report.resolve(id, [
  "status": 0,
  "stdout": "region\neast    12\nwest     7\nName: total, dtype: int64\n"])
_ = try await report.next()

let result = try report.result()!.get()
let stdout = result.value?["stdout"]?.string
precondition(stdout == "region\neast    12\nwest     7\nName: total, dtype: int64\n")
print(stdout ?? "", terminator: "")
