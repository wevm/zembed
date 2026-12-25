// Total an order with Python on the private files.
import Zembed

let runtime = try await Runtime.create(
  Create(tools: [fs(), python()], files: [("/work/order.csv", Array("apple,3,0.5\npear,2,1.25\n".utf8))]))

// Python reads and writes the files the host sees. No code reaches the host.
let result = try await runtime.py.exec(
  """
  rows = [line.split(',') for line in open('order.csv')]
  total = sum(int(n) * float(price) for _, n, price in rows)
  open('total.txt', 'w').write(f'{total:.2f}')
  print(total)
  """)
precondition(result.stdout == "4.0\n")
print(result.stdout, terminator: "")
