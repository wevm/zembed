/** Publish a review without publishing a later edit. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})
await using branch = await os.fork()
await branch.fs.writeFile({ path: 'price.txt', data: '21', mode: 'replace' })
const changes = await branch.diff()
await branch.fs.writeFile({ path: 'price.txt', data: '23', mode: 'replace' })
const result = await os.apply({ changes })
console.log(result.status, (await os.fs.readText({ path: 'price.txt' })).text)
