# Native Nanocode workspace comparison

The [table](results.md) compares the Rust `Os` mount with direct Nanocode `MemStore` calls.
The [adapter](../../../adapters/nanocode/) uses its default local journal, not optional gates.
Both use Nanocode `3bd6e6f9e1b4343e962145e738f57ea18c12ac04` and the same [driver](driver.rs).

## Costs on this run

Mounted lost on median wall time, CPU and peak RSS in every row. At 1, 10 and 50 owners,
warm edits took 506, 787 and 816 times the direct median wall time. The mounted executable
grew by 2,693,688 bytes relative to direct.

Each warm edit added 16,443 journal bytes. Five writes retained 82,351 bytes per owner including
the claim. Resume added nothing. Each stale edit added 4,142 bytes. Each path returned 1,220
expected conflicts and no unexpected errors across 60 runs.

The benchmark used adapter `lib.rs` at SHA-256
`a8553e48a251b2f64d9e72bedc6091652bfc88e3ad5ad0a646512d1648ba4e9c` and `journal.rs` at
`5bdceb031e0f2e6817d29168ca2ead2a3f01b92237cabc13253a269a8a15d298`.

## Reproduce

```sh
# From the zembed root on Linux x86-64, with CPU 3 available and a local filesystem.
cd bench/mounts/nanocode
source ~/.cargo/env
cargo build --release --locked --examples -j2
taskset -c 3 python3 sample.py > samples.csv
python3 report.py < samples.csv > results.md
python3 report.py --uphill < samples.csv > uphill.txt
```

The [samples](samples.csv) record total phase times in ns. The [Uphill inputs](uphill.txt)
use phase totals in ms and sizes in bytes. Redirect the last command to `>> "$UPHILL_METRICS"`
for fresh inputs. The report rejects missing trials and unexpected conflict counts.

## Workload

Each trial starts fresh processes in alternating order. Each holds 1, 10 or 50 independent
stores and live owners at once. The driver visits owners serially. It compares every successful
write with all 4,096 expected bytes and the expected version.

1. **Cold.** Create stores and write `A` bytes into empty workspaces. The mounted path creates
   directories, provisions journals, opens `Os::create_lite` with `fs`, claims mounts and appends.
   Direct uses `Store::load`, `Manifest::apply`, `Batch::new` and `Store::commit` throughout.
2. **Warm.** Replace the entire file four times with `B`, `C`, `D` and `E` bytes at revisions
   1 through 4. Both paths hash each fresh blob and use the same caps, mode and timestamp source.
3. **Resume.** Drop sessions and handles, retain each store, then reopen. Mounted creates new
   workers and owners, claims new epochs and replays the final request with its original ID.
   Direct reopens handles and reads the current manifest and blob. Both must return `E` at 5.
4. **Stale.** Try `X` at revision 1 with a fresh effect ID. Both paths must reject each edit.
   After timing, the driver confirms the original `E` bytes at version 5 in every store.

## Limits

Direct supplies neither receipts nor fencing. Only mounted pays for locks, reservation, intent,
receipt, quota accounting and file and directory sync. The delta includes all that work, not
just mount validation. A current read cannot replace receipt replay after another writer commits.

`MemStore` cannot survive process exit. Resume measures owner handoff, not crash recovery.
The comparison excludes process launch, cleanup, scripts, remote stores and concurrent writers.
Journal bytes sum file lengths after each phase, not blocks, transient reservations or write I/O.
JSON receipt size depends on byte values. These payloads use two-digit byte codes.

The driver uses monotonic wall time and `cpu-time` for process CPU without unsafe benchmark code.
It records `/proc/self/status` `VmHWM` after each phase, a cumulative peak, not live memory.
Each pair uses ranks 10 and 19 of 20 trial averages. The table divides times by operation count.

The orb ran Linux 6.1.190+ on four KVM vCPUs, Intel Xeon at 2.60 GHz, with ext4 on `/dev/root`.
Rust 1.100.1 used release, fat LTO, one codegen unit and stripped symbols. Zig 0.17.1 built the
ReleaseSafe bridge. Binary sizes cover benchmark executables, not libraries.

Other builds shared the orb. CPU affinity does not isolate a core or disk. The run retains all
outliers. Timer overhead matters for short direct calls. Wall times include scheduler and sync
delays. No run establishes a physical storage durability guarantee.
