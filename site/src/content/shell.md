# Shell

Register `sh()` to run a shell script without starting a host process. Add `fs()` to
share private files with direct file calls. The shell never searches the host's `PATH`
or imports its environment.

TypeScript loads `zembed-sh.wasm` for `sh()` and `zembed-fs.wasm` for files alone.
When both programs share a machine, supply only `zembed-sh.wasm` to `fs({ module })`
or omit the module to load the bundled image.

**Example: inspect an append before execution.**

```ts
// Inspect the whole script before appending to a private file.
import { Os } from 'zembed/lite'
import { fs, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [fs(), sh()] })
const source = 'printf A >> log; cat log'
const inspection = await os.sh.inspect({ source })
if (inspection.supported) {
  const result = await os.sh.exec({ source })
  console.log(result.exitCode, new TextDecoder().decode(result.stdout))
} else console.log(inspection.reasons)
```

This prints `0 A`. `inspect` lists literal `commands`, distinct `missing` names and
`reasons` with UTF-8 byte offsets. It checks even branches that execution skips, without
expanding arguments or opening files.

### Script syntax

Separate commands with newlines or `;`. Use `&&` for success, `||` for failure and `|`
to pipe stdout into the next command. The last stage sets pipeline status.

Standalone assignments set local variables. `$name`, `${name}` and `$?` expand inside
double-quoted `printf` values. Use literal command names and redirect paths. Globs,
command substitution and background jobs lack support.

### Private files

`ls .` lists immediate names in byte order and skips dot names. `rm -f note` removes
one file and ignores a missing file. Both require `fs` and run outside pipelines.

Use `sort -n scores | cat` to read one literal file through a filter. A file operand
replaces pipeline input after the shell opens explicit redirects.

Inspection follows literal scripts inside wrappers such as `bash -lc 'cargo build'`.
The shell never runs these wrappers or Python. Choose another executor only before
dispatch and never on denial.

### Scope and results

For this script, `os.scope({ programs: ['sh', 'fs', 'printf', 'cat'] })` retains the
interpreter, file access and both commands. The view's directory and path grants still
apply. `supported` does not guarantee a successful file operation.

`exec` returns `stdout` and `stderr` as byte arrays, even for a nonzero `exitCode`.
Invalid syntax, denial and exhausted limits reject the call. Source and each captured
stream have separate 64 KiB ceilings.

Each call starts with fresh variables. A runtime error can leave earlier writes in the
private volume. The shell has no resume operation, and repeating an append can duplicate data.

### Live files

Register `fs()` and a worker for `/w` alongside `sh()`. Grant read for `cat /w/log`
and both read and write for `printf A >> /w/log`. Inspection and skipped branches
never claim the worker. The first live request fences earlier claims.

`>>` can create a file. `>` reads an existing revision and replaces it conditionally.
The worker cannot list or remove files through the shell. A lost reply stops the
script without a retry, even when the worker already committed the write.

> **Distinguish scripts from jobs.**
>
> `sh()` also registers 37 [direct utility names](#utilities). A [job](#jobs) can run one without permission to interpret scripts.
