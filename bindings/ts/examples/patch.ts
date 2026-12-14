/** Search and patch a private file, then read it after unlink. @module */
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/src/price.txt': '19\n' },
  permissions: { read: ['/work/src'], write: ['/work/src'] },
  programs: [fs()],
})

console.log(await os.fs.glob({ path: 'src', pattern: '*.txt' }))

const { matches } = await os.fs.grep({ path: 'src', text: '19' })
const match = matches[0]
if (!match) throw Error('Expected a price.')

const { file } = await os.fs.readText({ path: match.path })
const result = await os.fs.applyPatch({
  ifVersion: file.version,
  patch: `--- a/price.txt
+++ b/price.txt
@@ -1,1 +1,1 @@
-19
+21
`,
  path: 'src',
})
if (result.status !== 'committed') throw Error(result.status)

// The handle still refers to the same file after its last name disappears.
const handle = await os.fs.open({ path: file.path })

try {
  await os.fs.rename({ path: file.path, to: 'src/old.txt' })
  await os.fs.rm({ path: 'src/old.txt' })

  const copy = await handle.dup()
  try {
    const buffer = new Uint8Array(2)
    const count = await copy.readInto({ buffer })

    console.log(new TextDecoder().decode(buffer.subarray(0, count)))
  } finally {
    await copy.close()
  }
} finally {
  await handle.close()
}

await checkRollback()

async function checkRollback() {
  await using owner = await Os.create({ files: { '/work/a': '猫\n19\n' }, programs: [fs()] })
  const reader = owner.scope({ permissions: { read: ['/work'] } })

  const hits = await reader.fs.grep({ path: '/work', text: '19' })
  const hit = hits.matches[0]
  if (!hit || hits.matches.length !== 1) throw Error('Expected one price.')

  const { path } = hit
  const original = await reader.fs.readText({ path })
  // The second hunk expects 20, so the first hunk must leave 猫 intact.
  const change = await owner.fs.applyPatch({
    ifVersion: original.file.version,
    patch: `--- a/a
+++ b/a
@@ -1 +1 @@
-猫
+X
@@ -2 +2 @@
-20
+21
`,
    path: '/work',
  })

  const denied = await reader.fs.rm({ path }).then(
    () => false,
    (error: unknown) => error instanceof Os.HostError && error.code === 'denied',
  )

  const opened = await reader.fs.open({ path })
  try {
    await owner.fs.rm({ path })

    const buffer = new Uint8Array(32)
    const bytes = buffer.subarray(0, await opened.readInto({ buffer }))
    if (!bytes.length) throw Error('Expected private text.')

    const text = new TextDecoder('utf-8', { fatal: true }).decode(bytes)
    console.log(
      `M2 ${path}:${hit.line}:${hit.startByte}-${hit.endByte}` +
        ` no-match=${change.status === 'no-match'} denied=${denied}` +
        ` unlinked=${JSON.stringify(text)}`,
    )
  } finally {
    await opened.close()
  }
}
