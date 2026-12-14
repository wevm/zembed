# SH-019. Finite filters and random choices

**Five utilities operate on literal arguments, stdin, variables and explicit entropy bytes.**

## Motivation

Path cleanup needs no filesystem. Variable substitution needs no process environment.
Random choices must stop when the caller's supply runs out.

## Design

```text
arguments -> syntax check -> finite operation -> stdout, stderr, status
                             ^
stdin, variables, entropy ---+
```

### Ordering

`tsort [-]` reads up to 1024 pairs from stdin. Space, tab and LF separate tokens. Reject NUL.
Each pair orders its first token before its second. Equal tokens declare a node without an edge.

Queue initial roots in byte order. Emit one node per line and append new roots in reverse
edge input order. An odd token count reports an error without output. A cycle reports a loop,
breaks it and continues. Both errors return one.

For a loop, start at the smallest remaining node. Follow the first live predecessor in input
order until a node repeats. Emit the cycle on stderr from that node in forward order.
Release that node. Complex cycles can differ from GNU `tsort` in order and diagnostics.

### Variables and paths

`envsubst [FORMAT]` replaces `$NAME` and `${NAME}` in stdin with the first matching `env`
value or the empty string. Names start with an ASCII letter or underscore and continue with
those bytes or decimal digits. Never expand a value again.

A format selects only names it references. Allow 256 references and 1024 variable entries.
`envsubst -v FORMAT` or `envsubst --variables FORMAT` lists each reference on its own line,
including duplicates, without reading stdin. Reject formats that start with a hyphen.

`realpath -ms PATH...` also accepts `-sm`. Require absolute paths. Collapse slashes, skip `.`,
and remove one component per `..` without crossing root. Emit one path per line. No directory
lookup or symlink resolution occurs.

### Entropy

`uuidgen` accepts no options or one of `-r` and `--random`. Take the first 16 bytes in order,
set the version and variant bits and emit a lowercase UUIDv4 with LF.

`shuf` takes separate options before operands. `--` ends options. Choose one source:

- **Stdin.** No operands or `-`. Split at LF and keep a final fragment.
- **Arguments.** `-e` treats each operand as one record.
- **Range.** `-i L-H` generates decimal integers from L through H inclusive.

`-z` replaces LF with NUL for input and output. Terminate every output record.
`-n N` takes at most N records. `-r` requires `-n N` and takes N samples with replacement.
An empty population with positive repeat count reports an error and returns one.

Counts and endpoints use decimal `u32`. Limit the population and repeat count to 65536 each.
Without replacement, swap each next position with a uniform choice from the remaining suffix.
With replacement, choose from the entire population each time.

For two through 256 choices, read one byte. For more, read two bytes in little-endian order.
Discard the incomplete final group of values before reduction modulo the number of choices.
A single choice needs no draw.

## Laws and invariants

- **Authority.** Both random commands require nonempty `entropy`. Missing or insufficient bytes
  return `Denied` before output. `shuf` uses at most the first 1 MiB.
- **Consumption.** Each draw advances past all bytes it reads, even on rejection. The caller
  supplies fresh bytes across calls. No command opens files, reads devices or starts processes.
- **Bounds.** Allow 65536 arguments without NUL and 1 MiB total argument bytes. Reject other
  syntax as `Unsupported`. Limit stdin filters to 1 MiB. Scratch and output use caller buffers.
- **Progress.** Each graph step emits one node. Each shuffle step commits a choice or consumes
  entropy. Success returns zero.

## Alternatives

A generator could extend a short seed but would hide exhaustion. Direct draws make the caller's
entropy budget observable. A relative path would need a separate working directory contract.

## Verification

Compare acyclic graphs and absolute paths with GNU coreutils 9.7. Check cyclic graphs for
status one and one emission per node. Compare variable selection with Git's `sh-i18n--envsubst`.
Compare shuffle multisets rather than random order.

For `shuf -i 1-3`, bytes `ff 02 01` reject 255 then emit 3, 1 and 2. Remove the last byte and
require `Denied`. Compare UUID bytes with Python's `uuid.UUID(bytes=data, version=4)` and
deny a 15-byte input.

## References

[Native implementation](../../../src/utils/misc.zig) and
[utility coverage](../000-overview/README.md#utility-coverage).

### Prior art

- **Nano.** Revision `3bd6e6f9`, `crates/patches/psh/crates/psh-utils/src`, supplies the option
  comparison in `lines.rs`, `small.rs` and `realpath.rs`. This subset excludes host fallback.
- **UUID.** [RFC 9562 section 5.4](https://www.rfc-editor.org/rfc/rfc9562#section-5.4) defines
  the version and variant positions.
- **Variables.** [GNU gettext](https://www.gnu.org/software/gettext/manual/html_node/envsubst-Invocation.html)
  defines the substitution grammar without shell execution.
