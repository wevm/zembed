/** Edit one observed file without starting an interpreter, then read its metadata. @module */
import { Sandbox } from 'zembed/lite'
import { fs } from 'zembed/tools'

await using sandbox = await Sandbox.create({
  files: { '/work/price.txt': '19' },
  tools: [fs()],
})

const reader = sandbox.scope({ permissions: { read: ['/work/price.txt'] } })
const { file } = await reader.fs.readText('price.txt')
reader.revoke()
const result = await sandbox.fs.edit(file, { oldText: '19', newText: '21' })
console.log(result.status)

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
await sandbox.fs.chmod('price.txt', 0o600)
await sandbox.fs.utimes('price.txt', new Date(0), new Date(1_000))
await sandbox.fs.symlink('price.txt', 'latest')
await sandbox.fs.link('price.txt', 'copy.txt')
const { mode, mtimeMs, nlink } = await sandbox.fs.stat('latest')
console.log(mode.toString(8), mtimeMs, nlink, (await sandbox.fs.lstat('latest')).type)
