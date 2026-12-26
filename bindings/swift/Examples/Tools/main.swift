// Call one tool from the shell, Python and JavaScript, on the files they share.
import Zembed

let runtime = try await Runtime.create(
  Create(tools: [
    python(), sh(),
    tool("market").action("price") { _, item in item.string == "tea" ? 21 : 4 },
  ]))

// Each script adds a price to the total in the shared file.
_ = try await runtime.sh.exec("market.price tea > total.txt")
_ = try await runtime.py.exec(
  """
  total = int(open("total.txt").read()) + tools.market.price("milk")
  open("total.txt", "w").write(str(total))
  """)
let result = try await runtime.js.exec(
  """
  const total = await tools.fs.readFile('total.txt', 'utf8')
  text(Number(total) + (await tools.market.price('tea')))
  """)
precondition(result.output == [.text("46")])
print(result.output)
