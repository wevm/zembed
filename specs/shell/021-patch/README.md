# SH-021. Patches and blob IDs

**Apply one unified diff to one explicit target or compute a Git blob ID without a repository.**

## Motivation

Diff headers grant no authority. A stale snapshot or a mismatch in the final hunk must not
leave earlier edits in the target. A blob ID needs only stdin, not an object store.

## Design

```text
patch FILE                 snapshot + target -> compare -> validate stdin -> commit
git hash-object --stdin    header + stdin    -> SHA-1  -> lowercase hex + LF
```

Accept exactly these two argument forms. Reject empty names, leading hyphens, NUL, CR, LF,
tab and `/dev/null`. Match FILE by bytes in both host tables. Compare the entire snapshot
with the current target, including its length, before parsing stdin.

Require LF records. Start with `--- FILE` and `+++ FILE` or `--- a/FILE` and `+++ b/FILE`.
Ignore label metadata after a tab. Require one or more ordered, disjoint hunks and no other
records. Each `@@ -start,count +start,count @@` header may end with a space and a description.

Use decimal `u32` fields. Omitted counts mean one. Nonempty ranges start at line one or later.
For an empty range, start counts preceding lines. Check both positions and counts. Copy gaps
and the tail unchanged. Match context and deletions exactly. Each hunk must add or remove a line.

A space marks context, `-` a deletion and `+` an addition. The next record may read
`\ No newline at end of file` to remove the preceding LF at the corresponding file end.
On success print `patching file FILE` and LF. Never search for offsets or reverse a diff.

For Git, hash `blob `, the decimal byte length, one NUL and all stdin bytes in order.
Print 40 lowercase hexadecimal digits and LF. Reject `-w`, paths and all other options.
Neither utility opens files, starts processes or uses the network.

## Laws and invariants

- **Authority.** Missing grants return `Denied`. An absent or stale target or old-line mismatch
  returns status one. Success returns zero. Unsupported syntax returns `Unsupported`.
- **Bounds.** Invalid target lengths, output beyond `u32` or insufficient capacity return `Limit`.
- **Atomicity.** Failure preserves all targets and stdout. Neither command writes stderr.
  The host supplies unique names, stable inputs and exclusive, disjoint writable buffers.

## Alternatives

A staged replacement needs scratch proportional to output. Two forward passes over immutable
bytes validate all hunks and capacities before mutation with constant auxiliary space.

## Verification

Compare stdout and target bytes with `patch FILE` on exact GNU `diff -U0` through `-U3`
inputs. Include missing final newlines and empty ranges. Compare binary and empty input with
`git hash-object --stdin` in SHA-1 mode.

Check a stale target, a bad second hunk, a second file and short target and stdout buffers.
Require no writes even where GNU patch would keep successful hunks or create a reject file.

## References

[Native implementation](../../../src/utils/patch.zig) and [file changes](../017-change/README.md).

### Prior art

The [GNU unified format][gnu] defines hunk ranges and record prefixes.
The [Git object format](https://git-scm.com/book/en/v2/Git-Internals-Git-Objects)
defines the blob header that precedes the input bytes.

[gnu]: https://www.gnu.org/software/diffutils/manual/html_node/Detailed-Unified.html
