/** Edit one observed file without starting an interpreter. @module */
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

const { file } = await sandbox.fs.readText({ path: 'price.txt' })
const result = await sandbox.fs.edit({ file, oldText: '19', newText: '21' })
console.log(result.status)
