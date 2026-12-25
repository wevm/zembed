/**
 * Answer an agent's pandas script from the harness, as a Hand on the host would.
 * @module
 */
import { Runtime } from 'zembed'
import { fs, python } from 'zembed/tools'

await using runtime = await Runtime.create({
  files: { '/work/sales.csv': 'region,total\neast,5\nwest,7\neast,7\n' },
  tools: [fs(), python()],
})
using report = runtime.py.spawn(`
import pandas as pd
sales = pd.read_csv('sales.csv')
print(sales.groupby('region')['total'].sum())`)

// pandas is a C extension, so the cell yields the whole script before it runs.
const call = (await report.next())!.pending[0]!
if (call.type === 'tool') console.log(call.name) // py.command
report.resolve({
  id: call.id,
  value: { status: 0, stdout: 'region\neast    12\nwest     7\nName: total, dtype: int64\n' },
})
await report.next()

if (report.result?.status === 'ok') console.log(report.result.value?.stdout)
// region
// east    12
// west     7
// Name: total, dtype: int64
