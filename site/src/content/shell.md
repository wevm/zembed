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
} else {
  console.log(inspection.reasons)
}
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

Inspection follows literal scripts inside wrappers such as `bash -lc 'cargo build'`.
The shell never runs these wrappers. Choose another executor only before dispatch
and never on denial.

### Embedded Python

Register `python()` alongside `sh()` and retain both `sh` and `py` in the scope.
The shell passes standalone `python` and `python3` commands to [Python](#python)
through `py.command`. Use either name in a list with `;`, newlines, `&&` or `||`.

**Example: run two calculations.**

```ts
// Run the second command only if the first succeeds.
import { Os } from 'zembed/lite'
import { python, sh } from 'zembed/programs'

await using os = await Os.create({ programs: [sh(), python()] })
const view = os.scope({ programs: ['sh', 'py'] })

const result = await view.sh.exec({ source: `python -c 'print(6)' && python3 -c 'print(7)'` })
console.log(new TextDecoder().decode(result.stdout).trim())
```

This prints `6` and `7` on separate lines. Each command starts with fresh globals.
Python commands cannot join a pipeline, use redirection or resume after interruption.

Without `python()`, the shell reports an unsupported command. If the owner registers
Python but the scope excludes `py`, the shell reports a denial instead. In either case,
`exec` stops before the first command and never falls back to host Python.

### Private files

`ls .` lists immediate names in byte order and skips dot names. `rm -f note` removes
one file and ignores a missing file. Private file commands require `fs` and run outside pipelines.

`cp a b` copies up to 65,536 bytes and `mv a b` renames a file. `touch a` creates
a missing file without clearing an existing one. `truncate -s 0 a` empties or creates it.
These commands reject live paths and check both operands before the list runs.

Use `sort -n scores | cat` to read one literal file through a filter. A file operand
replaces pipeline input after the shell opens explicit redirects.

### Scope and results

For the append example, `os.scope({ programs: ['sh', 'fs', 'printf', 'cat'] })` retains the
interpreter, file access and both commands. The view's directory and path grants still
apply. `supported` does not guarantee a successful file operation.

`exec` returns `stdout` and `stderr` as byte arrays, even for a nonzero `exitCode`.
Invalid syntax, denial and exhausted limits reject the call. Source and each captured
stream have separate 64 KiB ceilings.

Each call starts with fresh variables. A runtime error can leave earlier writes in the
private volume. Repeating `exec` after a lost reply can duplicate an append.
Use a [stored shell list](#stored-shell) for resumable `/w` operations.

### Live files

Register `fs()` and a worker for `/w` alongside `sh()`. Grant read for `cat /w/log`
and both read and write for `printf A >> /w/log`. Inspection and skipped branches
never claim the worker. The first live request fences earlier claims.

`>>` can create a file. `>` reads an existing revision and replaces it conditionally.
If the lookup reports a missing file, `>` requires a worker that can create it atomically.
If a peer creates the file first, the script stops with a conflict and preserves the peer's bytes.
A lost reply stops the script without a retry, even if the worker committed the write.

`ls /w` needs `read` and `list`. `rm -f /w/log` needs `read`, `write` and `remove`.
Removal checks the revision from the lookup. Neither command runs in a pipeline.

Python commands in the list share the worker claim. `open('/w/log', 'w')` truncates
at the observed revision or creates an absent file. Each later write appends separately.
Direct `py.exec` and `py.command` calls keep their private filesystem.

> **Distinguish scripts from jobs.**
>
> `sh()` also registers [direct utilities](#utilities). A [job](#jobs) can run one without permission to interpret scripts.
