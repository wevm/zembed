/** Edit one observed file without starting an interpreter. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price.txt': '19' },
  programs: [fs()],
})

const { file } = await os.fs.readText({ path: 'price.txt' })
const result = await os.fs.edit({ file, newText: '21', oldText: '19' })

console.log(result.status)
