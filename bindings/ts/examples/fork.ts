/** Publish a review without publishing a later edit. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

await using branch = await os.fork()
await branch.fs.writeFile({ data: '21', mode: 'replace', path: 'price.txt' })
const changes = await branch.diff()

// The review still contains 21 after the branch moves on to 23.
await branch.fs.writeFile({ data: '23', mode: 'replace', path: 'price.txt' })

const result = await os.apply({ changes })
const published = await os.fs.readText({ path: 'price.txt' })

console.log(result.status, published.text) // committed 21
