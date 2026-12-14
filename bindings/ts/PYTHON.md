# Run embedded Python

## Overview

`python()` adds `os.py` to one machine. Each call starts a fresh WebAssembly instance without a
shell, host Python, host imports or host files. The interpreter shares only the view's private files.

## Walkthrough

The [example](examples/python.ts) grants read access to one private file. It prints `42` and `hello`.

```ts
// Install only Python and private files.
import { Os } from 'zembed/lite'
import { fs, python } from 'zembed/programs'

await using os = await Os.create({
  files: { '/work/price': '21' },
  programs: [fs(), python()],
})

const view = os.scope({ permissions: { read: ['/work/price'] } })
const result = await view.py.exec({ source: "print(2 * int(open('price').read()))" })
console.log(result.stdout.trim())

const echo = await os.py.command({ argv: ['python3', '-c', 'print(input())'], stdin: 'hello\n' })
console.log(echo.stdout.trim())
```

## Use cases

Use `exec` for source and optional `args`. Use `command` for an argument vector that starts with
`python` or `python3`. Both return `stdout`, `stderr` and `code`, even for guest exceptions.

Both calls accept `stdin`, `fuel` and `packages`. Fuel defaults to 10 million units or the lower
view ceiling. Each call starts without optional packages unless `packages` names them explicitly.
The start frame and each file reply must fit in 256 KiB of UTF-8 JSON.

## Next steps

Use `zembed/lite` with `programs: [python()]` to deny all file access. The regular `zembed` entry
keeps JavaScript and private files by default. Narrow a view with `scope({ programs: ['py'] })`
to retain Python alone.
