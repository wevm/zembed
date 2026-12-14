# Private utilities

Installing a utility adds code. It exposes no host directory, environment, network, clock or subprocess.
The [shell](#shell) registers 42 names for direct [jobs](#jobs). The list counts aliases separately:

`awk`, `basename`, `cat`, `column`, `cut`, `dirname`, `echo`, `egrep`, `expand`, `expr`, `false`, `fgrep`, `fmt`, `fold`, `gawk`, `grep`, `gtimeout`, `head`, `jq`, `mawk`, `nawk`, `nl`, `paste`, `printf`, `rev`, `rg`, `sed`, `seq`, `sleep`, `sort`, `sponge`, `tac`, `tail`, `tee`, `timeout`, `tr`, `true`, `unexpand`, `uniq`, `wc`, `xargs`, `yes`.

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
