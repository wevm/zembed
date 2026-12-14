# Installation grants no host access

`zig build test:sdk:authority` compares native Zig, native Rust and TypeScript on optimized Wasm. `test:sdk:conformance` includes this gate. Each driver checks the public SDK against hand-computed outcomes before the runner compares transcripts.

## Reproduce the comparison

Run from the repository root with Zig 0.17.1, Binaryen 133, Rust 1.100.1, Node 26.13.1 and pnpm 12.18.0. The build selects the Node image on all three hosts. No live service, host mount or network grant participates.

```sh
# Build all hosts, repeat the comparison and measure equivalent successful grants separately.
zig build test:sdk:authority -j4
node tests/sdk/authority.ts
node tests/sdk/authority_performance.ts
```

The runner supplies two synthetic environment entries and the real path of the checkout's README. The guest probes existence only. HTTPS must return a permission failure, not a DNS error. A dropped callback must leave its call count unchanged.

Each native process has a ten-second timeout and an 8 MiB stdout cap. The drivers compare bytes, exit codes, errors, pending calls and new events. They translate SDK casing and byte containers into the same text rows. They never compare snapshot layout.

## The host owns every external effect

- **Programs.** Trust each registered command and tool as host code. The kernel cannot confine arbitrary code inside a callback. Validate inputs, charge effects and enforce cancellation there. Never fall back to host executables.
- **Files.** Keep `/work` private. Job scratch under `/tmp` lasts one job. Bind external files only through a provider that enforces path and symlink confinement. Installation alone supplies no provider.
- **Restore.** Authenticate the checkpoint, its owner, the registry and the grant ceiling together. Bind only the same or narrower rights. Journal effects and replies separately. Settle a pending call from its recorded outcome, never by dispatching it again.
- **Data.** Revocation stops new reads. It cannot erase values already in guest memory. One cell checks the initial environment. A separate cell first reads it after restore.
- **Publication.** Give workers scoped views. Keep fork, review approval and apply under owner control. Reject foreign or stale reviews. A blind writer cannot use a diff to infer prior bytes.

## The controls distinguish denial from a broken program

The reader can read `a/log` but cannot append or read `a2/log`. An explicit writer appends B. A shell pipeline appends C. Python reads `ABC` at 100,000 fuel. The host refuses one unit more. Dropping filesystem access yields a guest `PermissionError`. Dropping Python yields a host denial.

A combined scope grants writes only to `/work/a/log`. Python appends D and the shell reads `ABCD` relative to `/work/a`. M2 grep finds `BC` at bytes 1 through 2. A wider scan, a sibling open, a cross-root rename and a read-only removal all fail. The owner checks both files afterward.

The job child spends three steps and writes one scratch byte. Its parent spends three steps and reads that byte. Five fuel units or one I/O byte must stop the combined job. A command without a provider receives denial for `/work/log` after two steps.

Forks inherit fuel, memory, I/O, output and pipe ceilings. Each test requests one unit above each bound. The Rust I/O case failed on `4c266fa` and passed after `de6f813`. A fork of an interpreter owner cannot regain the programs or the price callback.

## Raw sample on Linux x86-64

The three hosts produced these rows on `ff7c136` plus the authority drivers. Each of nine producer and consumer pairs restored the same wait twice. Both restores retained call 1 without a new event. Resolving it returned `[null,null]` and `["green",null]` respectively.

```text
read=A
write=denied
empty=denied
widen=denied
sibling=denied
append=AB
shell-write=denied
shell-sibling=denied
utility=denied
shell-fuel=limited
pipeline=ABC
py=ABC
py-files=denied
py-limits=bounded
combined=ABCD
py-drop=denied
m2=/work/a/log:1-3
m2-cross=denied
tool=42
drop=permission-denied
regain=denied
fuel=limited
ambient=[null,false,"function"]
network=permission-denied
command allow=0 deny=denied child=failed:1
scratch private=7:6 none=13:4
pipeline fuel=5:limited io=1:limited
fork ceilings: equal allow, lower allow, raise fuel/memory limit
fork grants: write a allow, write b deny, restore write deny
fork review: a A->AX, blind empty deny, blind same bytes deny
fork apply: foreign conflict A, owner committed AX B
```

The optional Wasm control alternates two precreated sibling views with identical effective rights. It discards one warmup pair, times seven pairs and checks every result outside the timer. Values below show microseconds per operation to three decimals. They exclude scope creation and do not establish a speed advantage.

| Pair | Read inherited | Read explicit | Price inherited | Price explicit |
| --- | ---: | ---: | ---: | ---: |
| 1 | 2.536 | 1.902 | 293.831 | 335.322 |
| 2 | 1.245 | 4.526 | 307.471 | 400.345 |
| 3 | 1.618 | 1.205 | 287.541 | 346.350 |
| 4 | 0.995 | 0.561 | 265.941 | 320.820 |
| 5 | 0.611 | 0.496 | 235.469 | 236.470 |
| 6 | 0.757 | 1.132 | 229.981 | 260.946 |
| 7 | 0.507 | 0.991 | 227.167 | 264.327 |

Each batch on `8a58188` plus the original drivers ran 1,000 one-byte reads or 100 fresh JavaScript executions of `text(2 * await tools.price())`. This gate excludes native timing, live network providers and durable job restart.
