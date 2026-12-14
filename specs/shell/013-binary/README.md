# SH-013. Binary filters consume one input

The [binary utilities](../../../src/utils/binary.zig) use the same option parser for inspection and
execution. They read one byte slice and write to the caller's bounded stdout and stderr. They never
open files, start processes or read a clock.

## Motivation

Binary pipelines must preserve NUL bytes and reject expansions beyond the host budget.

## Design

Except for `dd` and `md5`, a final `-` denotes stdin. Numeric arguments use unsigned decimal
within 32 bits. An unsupported option, operand or number fails inspection. Execution rejects the
same syntax with `Unsupported` before output.

The dispatcher can resolve a single trailing file except for `dd`, `md5`, `xxd`, `gzip` and `gunzip`.
Checksums print the original label. Digest lines escape backslash, CR and LF and start with a
backslash if any escape applies. NUL termination disables escaping. CRC output uses literal names.

| Commands | Accepted forms |
| --- | --- |
| `base32`, `base64` | RFC 4648, `-d`/`--decode`, `-i`/`--ignore-garbage`, `-w N`/`--wrap=N`. Default width 76. Zero omits all line breaks. `base64` also accepts `-D` and `-b N`. |
| `md5sum`, `sha1sum`, `sha224sum`, `sha256sum`, `sha384sum`, `sha512sum`, `b2sum` | `-b`/`--binary`, `-t`/`--text`, `--tag`, `-z`/`--zero`. `b2sum` uses BLAKE2b-512. |
| `cksum` | POSIX CRC and length, `-z`/`--zero`, `--tag`, `--untagged`, `-a`/`--algorithm` with `crc`, `md5`, `sha1`, `sha224`, `sha256`, `sha384`, `sha512` or `blake2b`. |
| `md5` | Bare digest, `-p` echoes stdin first. `-q` and `-r` leave the stdin digest unchanged. |
| `shasum` | `-a`/`--algorithm` with `1` (default), `224`, `256`, `384`, `512`, `512224` or `512256`. Also `-b`/`--binary`, `-t`/`--text` and `--tag`. |
| `strings` | Printable ASCII and tab, minimum four bytes. `-a`/`--all`, `-w`/`--include-all-whitespace`, `-n N`/`--bytes=N`, `-N` for a positive number, `-o`, `-t`/`--radix` with `d`, `o` or `x`. |
| `xxd` | Hex and ASCII, plain `-p`, bits `-b`, initializer `-i`, uppercase `-u`, `-g N`, `-s N`, `-l N`, `-c N` from 1 to 256. `-p -c0` uses one line. `-r -p` reads whitespace and hex pairs without offsets or length limits. |
| `od` | `-A` with `d`, `o`, `x` or `n`, `-v`, `-j N`, `-N N`. One of `-b`, `-c`, `-d`, `-o`, `-x`, `-t c` or `-t` with `x`, `o` or `u` followed by `1`, `2` or `4`. |
| `hexdump` | `-v`, `-s N`, `-n N` and one of `-C`, `-b`, `-c` or `-x`. |
| `dd` | `bs=`, `ibs=`, `obs=`, `skip=`, `count=`, `status=none`, `status=noxfer`. Suffixes `b`, `k`/`K`, `M` and `G` scale by 512, 1024, 1024² and 1024³. |
| `gzip`, `gunzip`, `zcat` | `-c`/`--stdout`/`--to-stdout`, `-d`/`--decompress`/`--uncompress`, `-n`/`--no-name`, `-t`/`--test`. Both aliases decode by default. |

## Laws and invariants

- **Input.** Stdin and the base encoder's symbol count each fit in 32 bits. Writer exhaustion
  returns `Limit` through the dispatcher. These synchronous calls do not checkpoint or yield to the shell.
- **Decoding.** Invalid base input returns status 1. `base32 -d` keeps prior blocks but emits
  nothing from a short final block when input ends in `=`. A final newline permits implicit
  padding unless `-i` removes it first. `base64 -d` rejects `AA=\n` where GNU accepts it.
- **Hex.** Reverse `xxd` rejects nonhex junk rather than guessing where the data starts.
- **Dumps.** Words use little-endian order on every target. `hexdump -s` indexes stdin like a
  seekable buffer, unlike util-linux on a pipe.
- **Copies.** `dd` counts full input blocks and one possible short tail. It defaults to
  `status=noxfer` because the utility has no clock. No file operands or conversions apply.
- **Gzip.** Encoding uses stored DEFLATE blocks, not size reduction. Decoding accepts concatenated
  members and checks each payload CRC and length. It needs 64 KiB of scratch. The combined expansion
  limit is 64 MiB even for `-t`. Invalid data returns 1. Diagnostics can differ from GNU.

## Alternatives

Stored blocks trade compression for predictable work and a small encoder.

## Verification

The references are GNU coreutils 9.7, binutils 2.44, gzip 1.13, util-linux 2.41.5,
xxd 2024-12-07 and shasum 6.04. The `md5` stdin convention follows nano `3bd6e6f`,
`crates/patches/psh/crates/psh-utils/src/sum.rs`.

A scratch Zig 0.17.1 host compared stdout, stderr and status in 517 native cases, including empty
input, every byte value, repeated rows, invalid input and concatenated gzip members. GNU gzip also
decoded five native streams. A Wasm host compared stdout for all 20 names with native defaults.

The buffer host matched GNU `base32` stdout, stderr and status on 2,689 inputs each for `-d` and
`-di`. Cases included every string of `A` and `=` through nine bytes, valid and malformed tails,
and multiple blocks. `zig build test-utils` checks the tail and output limits.

## References

[Shell overview](../000-overview/README.md)

### Prior art

[RFC 4648](https://www.rfc-editor.org/rfc/rfc4648) defines the alphabets and padding.
