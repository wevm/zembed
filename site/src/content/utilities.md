# Private utilities

Installing a utility adds code. It exposes no host directory, environment, network, clock or subprocess.
The [shell](#shell) registers 65 names for direct [jobs](#jobs). The list counts aliases separately:

- **Binary stdin.** `b2sum`, `base32`, `base64`, `cksum`, `dd`, `gunzip`, `gzip`, `hexdump`, `md5`, `md5sum`, `od`, `sha1sum`, `sha224sum`, `sha256sum`, `sha384sum`, `sha512sum`, `shasum`, `strings`, `xxd`, `zcat`.
- **Selection.** `awk`, `egrep`, `fgrep`, `gawk`, `grep`, `jq`, `mawk`, `nawk`, `rg`, `sed`.
- **Text and numbers.** `basename`, `cat`, `column`, `cut`, `dirname`, `echo`, `expand`, `expr`, `factor`, `fmt`, `fold`, `head`, `nl`, `numfmt`, `paste`, `printf`, `rev`, `seq`, `sort`, `sponge`, `tac`, `tail`, `tee`, `tr`, `tsort`, `unexpand`, `uniq`, `wc`.
- **Process control and output.** `false`, `gtimeout`, `sleep`, `timeout`, `true`, `xargs`, `yes`.

Direct jobs and shell scripts use separate dispatchers. Registering a direct job does not enable every shell spelling.
For example, `base64` takes stdin and emits at most 16 KiB. It cannot open a host file.

**Example: sort two numbers without files.**

```sh
# Print 11 and 31 on separate lines.
printf '[31,11]' | jq '.[]' | sort -n | cat
```

Inspect the whole script before execution. A child scope without `sort` must reject the pipeline.
Never switch executors after a denial or after work starts. A known command can lack a requested flag.

### Supply only the requested data

| Resource | Host duty |
| --- | --- |
| Files | Bind guest paths to a private volume. Check resolved paths, links and both ends of a move. |
| Writes | Supply separate writable slots. Commit successful changes to the same volume only. |
| Environment | Pass selected names and values, never the process environment. |
| Identity and time | Supply virtual facts. Pass explicit entropy for random choices. |
| Network and external calls | Keep them outside utility dispatch. Require distinct grants and record each effect. |

Tag 1 file operands use only the private `/work` volume. Job-local `/tmp` scratch belongs to a separate file action. Tag 4 [network commands](#network) require separate registration, live grants and a host journal.

> **Registration does not imply recovery.**
>
> The [portable registry](#durable-jobs) accepts only `cat` on stdin and `pipe` with two `cat` stages.
