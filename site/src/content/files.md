# Search and patch private files

Install `fs()` alone to work in a private `/work` tree. The host supplies every seed and controls which paths each view may read or write. Installation grants no host files, network access, environment variables or external commands.

**Example: change a price and keep the original file open.** A search locates the price. A fresh read supplies the volume version that guards the patch.

```ts
// The private tree and its handles live only as long as the owner.
import { Os } from 'zembed/lite'
import { fs } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/src/price.txt': '19\n' },
  permissions: { read: ['/work/src'], write: ['/work/src'] },
  programs: [fs()],
})

const reader = os.scope({ permissions: { read: ['/work/src'] } })
const { matches, truncated } = await reader.fs.grep({ path: 'src', text: '19' })
const [match] = matches
if (truncated || !match || matches.length !== 1) throw new Error('Expected one price.')

const { file } = await reader.fs.readText({ path: match.path })
const handle = await reader.fs.open({ path: file.path })
try {
  const result = await os.fs.applyPatch({
    ifVersion: file.version,
    patch: '--- a/price.txt\n+++ b/price.txt\n@@ -1 +1 @@\n-19\n+21\n',
    path: 'src',
  })
  if (result.status !== 'committed') throw new Error(result.status)

  await os.fs.rm({ path: file.path })

  const buffer = new Uint8Array(2)
  const count = await handle.readInto({ buffer })
  console.log(new TextDecoder().decode(buffer.subarray(0, count))) // 21
} finally {
  await handle.close()
}
```

`glob` matches relative paths with `*`, `?` and `**` components. `grep` returns literal matches in path and byte order. Set `maxEntries`, `maxBytes` and `maxResults` separately. Check `truncated` before treating either result as exhaustive.

`applyPatch` accepts unified diffs for existing files. Use one section per file. A malformed patch returns `invalid-patch`, mismatched lines return `no-match` and a stale version returns `conflict`. None changes any file. Review fresh text before retrying.

Keep the owner and broader handles out of restricted callbacks. Each handle retains its original read grant across `rename` and `rm`. `dup` shares the next byte position. Pass `offset` for a positional read. Close each duplicate separately.

A [store](#stores) supports the same scans, ranges, patches and handles. A rename requires read and write access to the source and write access to the destination. Restore transfers the named files only. Reopen handles on the new owner.

Reuse the same buffer across calls to `readInto`. Only the first `count` bytes change. Zero means an empty buffer or end of file. Use `read` in TypeScript or Rust for a separate owned copy. Zig's `read` returns the filled slice of the caller's buffer.

Use a [private branch](#forks) to review edits or a [live mount](#mounts) to reach a host workspace. A private version cannot authorize a host operation or survive owner loss.

> **Separate file spaces.**
>
> Private paths start at `/work`. A [job](#jobs) keeps scratch files under `/tmp`, and only a mount session can reach `/w`.
