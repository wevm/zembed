# SH-000. Shell and utilities

**Zembed's shell runs its own parser, builtins and utilities on the caller's private files.** Direct commands, `wget`, remote Git and `curl` beyond GET remain proposed.

## Motivation

A harness needs to distinguish a literal argument from shell syntax. A pipeline must also
make progress when one stage fills a pipe while another waits for a file.

## Design

`sh()` registers the [shell](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/sh.html)
and its utilities. `runtime.sh.exec` accepts source. Implement the shell and utilities in Blood from
scratch. Use the same code on native and Wasm hosts.
Document the supported syntax and options separately from Bash and GNU utility compatibility.

```text
State at a pipeline boundary:
shell      parsed words and quoting | expansion cursor | variables | child IDs
utility    input cursor | work in progress | unacknowledged output
pipeline   open files | bounded pipes | wait tickets | remaining budget
```

### Direct commands

The proposed `runtime.command.exec({ name, args })` passes arguments literally. Only a shell
parses shell syntax. Resolve each name against the owner's registry, never the host's `PATH`.
Reject empty, missing or conflicting names before effects. Check aliases against the same grant.

`command({ name, run })` would supply a trusted host handler with scoped files, arguments,
streams and cancellation. As with custom tools, these arguments cannot confine host code.
Report supported aliases, utilities and modes per target, not merely the contents of a build.

### Script inspection

`runtime.sh.inspect({ source })` lets the harness choose one executor before dispatch. Use the
execution parser and the current view's command registry. Bound source bytes, nesting and
work. Never expand a word, open a file, invoke a callback or run a command during inspection.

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
Give each runnable stage a bounded slice. Charge native primitives and child commands against
the same total. A deadline cannot replace a fuel meter.

Check a utility at use, even when expansion supplies its name. A builtin must use the same
resource checks as an external command. A missing command or denial never selects a host shell.

### Tools and requests

A custom tool that the view grants is a command named after its action, such as `market.price`.
It takes at most one argument: JSON, or text when the argument is not JSON. The handler receives
the input JavaScript would send, so `market.price ACME` equals `tools.market.price('ACME')`.
Text prints as is, any other result prints as JSON, and `null` prints nothing. A failure prints
`market.price: MESSAGE` on stderr and exits 1. More than one argument exits 2. The command
leaves its standard input unread.

`curl` sends GET requests through the network tool, with `-f`, `-s`, `-S`, `-L` and `-o`. Without
`-L` it still follows redirects, since the runtime checks every hop itself. Another option exits
2 under `exec`, and goes to the host as `sh.command` under `spawn`.

A host can list up to 64 `hostCommands` for a `spawn` run. PATH does not find a listed command in
the runtime, so it goes to the host as an unknown one does. A function, a builtin and `sh` still
come first. The saved request holds the list, so a restored run sends the same commands. `inspect`
takes the same list and reports each listed command as `unknown`.

A command that waits parks its process as a full pipe does. Jobs and pipelines keep their
place, and no effect before the wait repeats. Under `spawn`, a checkpoint replays the script
from its journal instead.

### Pipes and output

Today a compound stage before the last one, such as a loop, runs as a process. It parks
before its next command once its pipe holds 64 KiB unread, unless a reader blocks on the pipe.
A stage that starts with `seq`, `yes` or `cat` runs as a process too. The utility parks within
its stream at the same mark and goes on from the next number, byte or file offset. `cat`,
`wc`, `head` and `grep` on standard input alone park on an empty pipe that a writer still
fills, and carry their counts, line numbers and partial word to the next call. They run as
processes too when their words name no file. `tail` on standard input alone leaves its last
lines or bytes unread in the pipe and parks until the pipe holds more, so the pipe holds only
that window and up to 64 KiB it consumed. Its `+N` form passes bytes on as `head` does.
`sort`, `tac` and `uniq -c` read their whole input. A stage that runs as a process holds
2 MiB of scratch, and a bound met in any stage ends the run with `limit`.
A parked call starts from the scratch its first
call started from. The shell waits while a new stage runs until it parks or ends, so stages
keep their order. Other simple stages run in the shell, and other utilities write or read
their whole stream in one step. Each pipe
holds at most an eighth of the run's memory. A writer past that bound receives SIGPIPE, and
a reader that then reads every byte fails the run with `limit`, unless SIGPIPE ended a
streaming reader such as `cat`.

Bound each pipe in bytes. A full pipe parks writers. Closing the last reader wakes writers
with `EPIPE`. Closing the last writer permits EOF only after buffered bytes drain. Cancellation
stops descendants and wakes blocked calls.

Register a wait and check readiness together. Match a reply to the request and generation,
not the slot alone. Retire the ticket before waking the stage. A late or duplicate reply
cannot wake another stage. A yield puts a stage at the tail of the ready queue once.

A write can accept a prefix. Reserve the bytes and completion together. A reader can drain
the pipe before the writer receives the count. Advance once by that count and offer only
the remaining suffix. A wait consumes nothing. Reject zero or excessive counts for nonempty writes.

Input defaults to EOF. Reject unsupported streams before dispatch. Drain stdout and stderr
even without a listener. Preserve bytes and exit codes. Mark a capped capture as truncated
and continue draining against the transfer budget. Output alone cannot establish publication.

### HTTP transport

The proposed `curl`, `wget` and Git utilities need a host transport. Require explicit hostname
grants. Reject URL credentials, unlisted hosts and nonstandard ports. A transport alone grants
no access. A scope can only remove hosts.

Check each resolved destination, including relative redirects. Require single-hop requests
without automatic redirects or retries. Only the host may select credentials for an approved
destination. Never forward credentials across origins or save them in guest state or checkpoints.

Advertise GET, HEAD, POST and PUT separately. Reject unsupported methods before dispatch.
Preserve ordered header pairs, binary bodies, response protocol, status, reason, final URL and
redirect count. Utility support does not expand [JavaScript policy](../../../bindings/ts/src/internal/Policy.ts).

Bound bytes and redirects across the exchange. Apply the earlier request or execution deadline
and propagate cancellation. Distinguish refusal, timeout, size, redirect and transport failures
from HTTP responses. For [handoff](../../core/004-handoff/README.md#automatic-checkpoints), record
each hop separately and never resend an unresolved request.

## Laws and invariants

- **Scheduling.** Yield returns the stage to the ready queue. A blocked stage needs a matching wake. Neither grants more fuel.
- **Streams.** Advance a write by the acknowledged count. Report EOF only after the last writer closes and the buffer drains.
- **Recovery.** A durable pipeline needs portable state for every stage, including undelivered counts. A local wake cannot restore a lost driver.

## Alternatives

[Direct commands](#direct-commands) accept literal arguments and need
no parser. Feeding source to a host shell instead would depend on the host's installed programs
and filesystem.

## Verification

The [execution model](../../core/001-execution/tla/Execution.tla) covers a one-byte pipe, not a shell.
Compare supported syntax with a pinned reference shell on defined POSIX inputs. Check exit
status, both output streams and final files on native and Wasm hosts.

- **Whole script.** Inspect `printf A >> log; cargo build` without `cargo`. Require `commands: ['printf', 'cargo']`, `missing: ['cargo']` and `supported: false`. No append occurs.
- **Nested calls.** Find `cargo` inside `echo "$(cargo build)"` and `timeout 5 cargo build`. Distinguish `"$cmd"`, `./build`, a local function and invalid syntax.
- **Mixed case.** Deny `sort` and omit `cargo`. Neither executor runs `sort; cargo build`. Revocation after inspection still prevents execution.
- **Descriptor order.** Redirect the producer's stdout to a file. The file receives the output and the pipe reader observes EOF.
- **Redirection.** Sort `Zoe\nAda\n` into a private file. After exit zero, `runtime.fs.readText` must return `Ada\nZoe\n` as text.
- **Partial write.** Drain `A` before the producer receives its count for `AB`. The next write must offer only `B`.
- **Denial.** Permit `sh` without `sort`. Neither a computed command name nor direct execution may run `sort`.
- **Binary output.** Send `ff 00 41`, emit `note` on stderr and exit 7. Preserve both streams and the code.
- **Redirect.** Redirect an allowed GET to an unlisted host. Require one transport call.
- **Git.** Fetch `info/refs?service=git-upload-pack`, then POST to `git-upload-pack`. Preserve content types and binary bytes.
- **Interrupted response.** Cancel, time out or exceed the byte cap. Require no partial success or late wake.
- **Recovery.** Stop after a server accepts a POST. Require the saved outcome or `uncertain`, never another POST.

### Utility coverage

Start with [workspace pipelines](../../core/004-handoff/README.md#recovery-across-programs).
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
the [HTTP cases](#http-transport) before advertising network support.

Pin the corresponding upstream tool version for each advertised behavior. Record differences
from Bash or the upstream utility instead of normalizing them away. Exercise empty matches,
binary input, error exits, cancellation and [deferred I/O](../../core/002-volume/README.md#live-workspaces).

## References

[Execution model](../../core/001-execution/README.md#laws-and-invariants) and [volume commits](../../core/002-volume/README.md)

### Prior art

[POSIX shell commands](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/V3_chap02.html)
define expansion and redirection order. Section 2.9.2 assigns pipe endpoints before redirections.

### Research

[Partial writes across shell pipeline checkpoints](research/README.md)

[Specs](../../README.md)
