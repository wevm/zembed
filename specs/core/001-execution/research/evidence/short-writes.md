# Empty pipes can still owe a writer an acknowledgment

**Save the accepted prefix separately from pipe contents.** A consumer can drain a pipe
before the producer learns how many bytes the pipe accepted. An empty queue cannot distinguish
that case from a write that never started.

```text
                       writer holds    pipe    reader has    count due
offer AB                    AB          []         -             -
   | accept A               AB          [A]        -             1
   v drain A                AB          []         A             1
------------------------ checkpoint before wake ----------------------
   |
   +-- trust pipe []   --> drop 0 bytes from AB --> send AB again
   +-- trust request   --> drop 2 bytes from AB --> stop early
   +-- trust count     --> drop 1 byte  from AB --> send B only
```

Offer `AB` to a one-byte pipe. Accept `A`, let the reader consume it, then checkpoint before
the writer wakes. Three implementations now disagree:

| Recovery rule | Next offer | Final reader output |
| --- | --- | --- |
| Infer progress from the empty pipe | `AB` | `AAB` |
| Advance by the requested length | Nothing | `A` |
| Deliver the saved count of one | `B` | `AB` |

[gVisor][pipe] keeps small writes atomic. Waiting for room for the entire request would
deadlock this smaller pipe even with a ready reader. A program that requires atomic records
needs an explicit bound that fits the pipe.

The [execution cases](../../tla/check.tsv) include a read before acknowledgment and a wrong count.
The [pipeline walk](../../../004-handoff/README.md#verification) adds two delivery orders,
one possible driver loss and two claimants. It reached 1,420 states and caught six faults.

This model assumes both external results already exist. It cannot settle an unknown write
to a live provider. That requires [destination evidence](../../../005-store/research/evidence/provider-fencing.md).

[pipe]: https://github.com/gvisor/gvisor/blob/fd71ae9235f9c2e1aaf24aa2e1ab2f4076fc32b9/pkg/sentry/kernel/pipe/pipe.go#L272-L292
