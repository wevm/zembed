/**
 * Total an order with Python on the private files.
 * @module
 */
import { Sandbox } from 'zembed'
import { fs, python } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/order.csv': 'apple,3,0.5\npear,2,1.25\n' },
  tools: [fs(), python()],
})

// Python reads and writes the files the host sees. No code reaches the host.
const result = await sandbox.py.exec(`
rows = [line.split(',') for line in open('order.csv')]
total = sum(int(n) * float(price) for _, n, price in rows)
open('total.txt', 'w').write(f'{total:.2f}')
print(total)`)
console.log(result) // { exitCode: 0, stderr: '', stdout: '4.0\n' }
