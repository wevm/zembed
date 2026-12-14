/** Leave a durable pending claim when the parent kills a blocked exchange. @module */
import * as Sqlite from 'node:sqlite'
import { Os } from 'zembed/lite'
import { local } from '../examples/network.js'

using db = new Sqlite.DatabaseSync(process.argv[2]!)
await using os = await Os.create({
  host: local(db, Number(process.argv[3])),
  permissions: { net: ['local.test'] },
})
await os.net.request({ id: 'cut', method: 'GET', url: 'https://local.test/hold' })
