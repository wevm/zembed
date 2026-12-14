/** Edit one observed file without starting an interpreter. @module */
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using sandbox = await Sandbox.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

const reader = sandbox.scope({ permissions: { read: ['/work/price.txt'] } })
const { file } = await reader.fs.readText({ path: 'price.txt' })
reader.revoke()
const result = await sandbox.fs.edit({ file, oldText: '19', newText: '21' })
console.log(result.status)
