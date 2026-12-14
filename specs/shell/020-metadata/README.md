# SH-020. Private metadata

**Each edit needs a writable slot for its exact name. A directory grants no other names.**

## Motivation

The caller can model a directory, permissions and links without exposing the host filesystem.
Neither a link target nor a temporary name grants access to a path.

## Design

The host supplies `nodes`, the entire private namespace for the call. Each `Node` borrows a
unique name, a distinct `*Node.State` and optional link storage. The host keeps writable
storage disjoint from other storage and inputs, and grants exclusive access during the call.

State holds `kind` (`absent`, `directory`, `file` or `symlink`), `mode` and `link_len`.
`writable` defaults to false. Modes record metadata only. The host maintains consistency
with any separate file snapshots and [edit targets](../017-change/README.md).

| Syntax | Effect |
| --- | --- |
| `mkdir DIR` | Create a directory with mode `0755`. |
| `rmdir DIR` | Remove an empty directory. Hidden children count. |
| `chmod MODE PATH` | Replace file or directory mode with three or four octal digits. |
| `ln -s TEXT LINK` | Copy nonempty literal text into the link buffer and set mode `0777`. |
| `readlink [-n] LINK` | Print link bytes and append LF unless `-n` occurs. |
| `tree [DIR]` | Print ASCII branches in byte order. Include the root. Count links as files. |
| `fd [WORD]` | Print matching paths in byte order with `/` after directories. |
| `mktemp [-d] TEMPLATE` | Create an empty file (`0600`) or directory (`0700`) and print its name. |

Names use relative slash paths without empty components, `.` or `..`. Listings default to
the explicit directory slot `.` and skip hidden descendants. Each present nested node needs
its parent directory. No command follows a link. Reject leading hyphens, NUL and other forms.

`fd` matches a basename substring of ASCII letters, digits, underscores and hyphens. An
uppercase letter selects case sensitivity. Otherwise fold ASCII case. An empty word matches
all visible entries. The host controls visibility through the table, not ignore files.

`mktemp` replaces the final run of at least three `X` bytes. Each consumes one caller entropy
byte modulo 62 into `ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789`.
Try one candidate. Require an absent writable node and, for a file, an absent exact target.
Set the target length to zero. This scheme offers no secrecy guarantee.

## Laws and invariants

- **Authority.** Missing grants, invalid parent chains and insufficient entropy return `Denied`.
- **Status.** Success returns zero. Wrong kinds, collisions and nonempty directories return one.
- **Atomicity.** Check capacity before any writes. Failure preserves stdout, nodes and targets.
- **Limits.** Accept at most 1024 nodes, 1024 temporary file targets, 64 path components and
  4096 bytes per argument, name or link. Listings need scratch for one pointer per node.
  Capacity exhaustion returns `Limit`. Unsupported arguments return `Unsupported`.

## Alternatives

The table avoids directory handles and recursive traversal. Pairwise validation costs at
most quadratic work in the node count. Listings sort pointers and count output before rendering.

## Verification

Create a link with one byte too little storage. Check the absent state and old bytes.
Try a temporary file with stdout one byte short. Check that both slots remain absent.
Compare `tree` and `fd` order for `d`, `d.a` and `d/L`.

## References

[Implementation](../../../src/utils/metadata.zig) and [node contract](../../../src/utils/node.zig).

### Prior art

Nano `3bd6e6f9`, `crates/patches/psh/crates/psh-utils/src`, supplies `mkdir.rs`, `rmdir.rs`,
`chmod.rs`, `ln.rs`, `readlink.rs`, `tree.rs`, `fd/` and `mktemp.rs`. These private variants
use no host paths, umask, locale, entropy source or clock.
