# SH-000. Shell and utilities

**Zembed's proposed shell will run its own parser, builtins and utilities in the caller's workspace.**

## Motivation

A harness needs to distinguish a literal argument from shell syntax. A pipeline must also
make progress when one stage fills a pipe while another waits for a file.

## Design

`sh()` registers the [shell](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/sh.html)
and its utilities. `os.sh.exec` accepts source. Implement the shell and utilities in Zig from
scratch. Use the same code on native and Wasm hosts.
Document the supported syntax and options separately from Bash and GNU utility compatibility.

```text
State at a pipeline boundary:
shell      parsed words and quoting | expansion cursor | variables | child IDs
utility    input cursor | work in progress | unacknowledged output
kernel     open files | bounded pipes | wait tickets | remaining budget
```

### Script inspection

`os.sh.inspect({ source })` lets the harness choose one executor before dispatch. Use the
execution parser and the current view's command registry. Bound source bytes, nesting and
work. Never expand a word, open a file, invoke a callback or start a job during inspection.

| Result field | Meaning |
| --- | --- |
| `commands` | Literal command names in parser walk order, including repeats. Resolve calls to local functions within the script. |
| `missing` | Distinct unregistered command names in first-use order. Never include a name that the scope denies. |
| `reasons` | Report `missing`, `dynamic`, `by-path`, `unknown`, `unsupported-syntax`, `unsupported-option` or `denied` with source locations. |
| `supported` | True only for a complete walk with no reasons. It describes static support and grants no authority. |

Inspect nested substitutions, function bodies, wrappers and literal scripts passed to another
shell. Report computed names as `dynamic` and unregistered paths as `by-path`. Only explicit
virtual aliases can match a path. Never strip `/usr/bin/` to find a registered basename.
Use `unknown` for other unresolved calls or options.

Report unsupported syntax separately from a malformed script. Reject invalid input and limit
exhaustion without returning a partial verdict. Only the harness may choose another executor
for the entire script under separate approval. A known denial takes precedence over missing commands.

Never reroute a denial, a failed inspection or any script after dispatch. Recheck names and
resources at use, even after a positive inspection. A runtime failure ends that attempt.

### Execution

Parse the complete script before dispatch. Reject unsupported syntax before any stage starts.
Expand words only when execution reaches their command. Connect each pipeline first, then
apply that command's redirections in source order. An append sends only the suffix.

Use one utility implementation for direct and shell calls. `cat` retains a chunk and its
write offset across waits. `sort` must bound its input and yield during comparison and merge.
The [kernel](../../core/001-kernel/README.md#program-admission) schedules each runnable stage.

Check a utility at use, even when expansion supplies its name. A builtin must use the same
resource checks as an external command. A missing command or denial never selects a host shell.

## Laws and invariants

- **Scheduling.** Yield returns the stage to the ready queue. A blocked stage needs a matching wake. Neither grants more fuel.
- **Streams.** Advance a write by the acknowledged count. Report EOF only after the last writer closes and the buffer drains.
- **Recovery.** A durable pipeline needs portable state for every stage, including undelivered counts. A local wake cannot restore a lost driver.

## Alternatives

[Direct commands](../../core/001-kernel/README.md#direct-commands) accept literal arguments and need
no parser. Feeding source to a host shell instead would depend on the host's installed programs
and filesystem.

## Verification

The [kernel model](../../core/001-kernel/tla/Kernel.tla) covers a one-byte pipe, not a shell.
Compare supported syntax with a pinned reference shell on defined POSIX inputs. Check exit
status, both output streams and final files on native and Wasm hosts.

- **Whole script.** Inspect `printf A >> log; cargo build` without `cargo`. Require `commands: ['printf', 'cargo']`, `missing: ['cargo']` and `supported: false`. No append occurs.
- **Nested calls.** Find `cargo` inside `echo "$(cargo build)"` and `timeout 5 cargo build`. Distinguish `"$cmd"`, `./build`, a local function and invalid syntax.
- **Mixed case.** Deny `sort` and omit `cargo`. Neither executor runs `sort; cargo build`. Revocation after inspection still prevents execution.
- **Descriptor order.** Redirect the producer's stdout to a file. The file receives the output and the pipe reader observes EOF.
- **Redirection.** Sort `Zoe\nAda\n` into a private file. After exit zero, `os.fs.readText` must return `Ada\nZoe\n` as text.
- **Partial write.** Drain `A` before the producer receives its count for `AB`. The next write must offer only `B`.
- **Denial.** Permit `sh` without `sort`. Neither a computed command name nor direct execution may run `sort`.

### Utility coverage

Start with [workspace pipelines](../../core/000-overview/README.md#recovery-across-programs).
For each name below, record supported flags, input formats and limits per target. These are
test targets. Registration alone does not establish support for any option.

| Workload | Commands and aliases to exercise |
| --- | --- |
| Search and selection | `fd`, `find`, `rg`, `grep`, `egrep`, `fgrep`, `xargs` |
| Structured data and scripts | `jq`, `sed`, `awk`, `gawk`, `mawk`, `nawk` |
| Streams | `cat`, `cut`, `head`, `nl`, `paste`, `rev`, `split`, `sponge`, `tac`, `tail`, `tee`, `tr`, `wc`, `yes` |
| Ordering and layout | `column`, `comm`, `expand`, `fmt`, `fold`, `join`, `shuf`, `sort`, `tsort`, `unexpand`, `uniq` |
| Paths and metadata | `basename`, `dirname`, `du`, `ls`, `readlink`, `realpath`, `stat`, `tree` |
| File changes | `chmod`, `cp`, `install`, `ln`, `mkdir`, `mktemp`, `mv`, `rm`, `rmdir`, `touch`, `truncate` |
| Binary data | `base32`, `base64`, `cmp`, `dd`, `hexdump`, `od`, `strings`, `xxd` |
| Checksums | `b2sum`, `cksum`, `md5`, `md5sum`, `sha1sum`, `sha224sum`, `sha256sum`, `sha384sum`, `sha512sum`, `shasum` |
| Archives | `gunzip`, `gzip`, `tar`, `unzip`, `zcat`, `zip` |
| Patches and repositories | `diff`, `patch`, `git` |
| Expressions and numbers | `expr`, `factor`, `numfmt`, `seq` |
| Environment and time | `date`, `env`, `envsubst`, `printenv`, `sleep`, `timeout`, `gtimeout`, `uuidgen`, `which` |

Check builtins, host commands and virtual host facts (`hostname`, `id`, `nproc`, `uname`,
`whoami`) separately. Test with and without Git. For `curl`, `wget` and remote Git, require
the [HTTP cases](../../core/001-kernel/README.md#http-transport) before advertising network support.

Pin the corresponding upstream tool version for each advertised behavior. Record differences
from Bash or the upstream utility instead of normalizing them away. Exercise empty matches,
binary input, error exits, cancellation and [deferred I/O](../../core/002-volume/README.md#live-workspaces).

## References

[Pipes and output](../../core/001-kernel/README.md#pipes-and-output) and [volume commits](../../core/002-volume/README.md)

### Prior art

[POSIX shell commands](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html)
define expansion and redirection order. Section 2.9.2 assigns pipe endpoints before redirections.

### Research

[Partial writes across shell pipeline checkpoints](research/README.md)

[Specs](../../README.md)
