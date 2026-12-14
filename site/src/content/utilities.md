# Private utilities

Installing a utility adds code. It exposes no host directory, environment, network, clock or subprocess.
Use literal input when a pipeline needs no files:

```sh
# Print 11 and 31 on separate lines.
printf '[31,11]' | jq '.[]' | sort -n | cat
```

Inspect the whole script before execution. A child scope without `sort` must reject the pipeline.
Never switch executors after a denial or after work starts. A known command can lack a requested flag.

## Supply only the requested data

| Resource | Host duty |
| --- | --- |
| Files | Bind guest paths to a private volume. Check resolved paths, links and both ends of a move. |
| Writes | Supply separate writable slots. Commit successful changes to the same volume only. |
| Environment | Pass selected names and values, never the process environment. |
| Identity and time | Supply virtual facts. Pass explicit entropy for random choices. |
| Network and external calls | Keep them outside utility dispatch. Require distinct grants and record each effect. |

## Preserve limits on resume

Intersect grants with current policy on each scope, fork, job and restore. Keep consumed fuel and
output charges. Reject incompatible images. Isolate mutable buffers between owners and forks.
Protect stored output as private data even after a grant expires.

Save pending replies, counts and pipe contents together. A drained pipe cannot reveal an accepted
byte count. Resume at the acknowledged offset. If the host cannot confirm a write, report uncertainty
instead of issuing it again.
