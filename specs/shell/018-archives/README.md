# SH-018. Archives use literal names and stdout

[Archive utilities](../../../src/utils/archive.zig) read stdin or an exact key in `Context.files`.
The key `-` selects stdin. No command resolves a path, follows a link or writes a file.
An absent key returns `Denied`. Inspection checks syntax only.

## Motivation

Member names come from untrusted archives. Listing and extraction must never turn them into host paths.

## Design

| Command | Behavior |
| --- | --- |
| `tar -tf archive [member ...]` | List names, one per line. |
| `tar -xOf archive [member ...]` | Concatenate regular file bodies. |
| `unzip -Z1 archive [member ...]` | List central directory names. |
| `unzip -l archive [member ...]` | List sizes, DOS dates and times, names and totals. |
| `unzip -p archive [member ...]` | Concatenate stored or deflated bodies after CRC checks. |
| `zip [-q0] - key ...` | Write a new ZIP with stored entries in argument order. |

Tar accepts a first option group without a dash, separate short options and `z` for gzip.
Without `f`, tar reads stdin. Tar also detects gzip by magic. A dashed group ends at `f`.
Tar checks header sums and requires two zero blocks. It accepts octal sizes and ustar prefixes.

Tar lists directories and links but emits no bodies for them. It rejects extended headers,
sparse files and concatenated gzip streams. ZIP excludes encryption, multiple disks and ZIP64.
Listing reads metadata only. ZIP creation uses midnight on 1980-01-01 and emits no progress text.

Direct jobs read one archive or stdin. A `zip` job accepts one relative file with no empty,
dot or parent components, backslashes or colons. Selectors never trigger additional reads.
The poll borrows 80 KiB on the stack for a 64 KiB window and up to 16 KiB of expanded tar.

Selection uses exact bytes in archive order. No selectors means all entries.
An unmatched selector returns status 2 for tar or 11 for unzip. Member operands cannot start
with `-` or contain `*`, `?` or `[`. Unsupported syntax or malformed data returns `Unsupported`.

## Laws and invariants

The parser accepts up to 64 nonempty arguments of at most 1,024 bytes each.
The host supplies fixed output and scratch buffers. Each snapshot and archive allows 4,096 entries.
The archive input and the total payload for ZIP creation each allow 16 MiB.

Tar reserves the declared gzip output in scratch, up to 16 MiB. ZIP charges selected compressed
and expanded bytes separately against 16 MiB each, even for repeated offsets.
Inflation uses a 64 KiB scratch window and a fixed destination of the declared length.
The utility dispatcher reports exhausted buffers as `Limit`.

## Alternatives

The option subset follows nano `3bd6e6f9`, `crates/patches/psh/crates/psh-utils/src/tar.rs`
and `zip.rs`. Unlike nano, `unzip -l` prints ISO dates like Debian UnZip 6.00.
The commands omit disk extraction, glob matching, updates and recursion.

## Verification

A native Zig host matched GNU tar 1.35 on eight plain and gzip cases.
It matched UnZip 6.00 on ten stored and deflated cases, including empty and binary members.
`unzip -t` accepted both entries from `zip -q0 - a b`.

## References

[Shell overview](../000-overview/README.md)

### Prior art

[GNU tar](https://www.gnu.org/software/tar/manual/html_node/Writing-to-Standard-Output.html) defines extraction to stdout.
