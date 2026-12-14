# Stored shell comparison

Run from the repository root on Linux with Zig 0.17.1, Python 3.10 or later, Git, tar and cc.
Fetch both revisions first. The driver creates `../follow-match` and refuses to overwrite a run.

```sh
# Build four stripped ReleaseSafe controls and compare their durable checkpoints.
python3 bench/stored-shell/run.py controls
# Snapshot the working SDK sources and build the fifth consumer.
python3 bench/stored-shell/run.py candidate
# Stop other work before this step.
python3 bench/stored-shell/run.py measure
```

| Consumer | SDK | Shell call | Owner allocator |
| --- | --- | --- | --- |
| live | e470039 | `exec` | Default |
| stored | e470039 | `advance` | Default |
| recycle | e470039 | `advance` | Host cache |
| prior | 27813d5 | `advance` | Default |
| candidate | Working tree | `advance` | Default |

Each process runs `printf AB >> /w/log; cat /w/log` for 1, 10 or 50 serial jobs on one scope.
The owner and scope grant 100,000 fuel and 8,388,608 bytes.
The scope allows `sh`, `fs`, `printf` and `cat` with a 128-byte read/write mount.

Cold starts before owner creation. Warm times the fourth batch on the same owner.
Every batch starts with an empty file, journal and store. Timing includes output checks and
release but excludes owner and store teardown. Peak RSS includes warmups.

The worker follows `tests/sdk/examples/mounts.zig` and checks the append and read records against
the cumulative file and revision. Each durable job loads and publishes five heads through
`MemoryStore`. The worker checks each request ID against the intent after heads two and four.
Live uses independent IDs and no checkpoints.

Before timing, the driver compares all durable checkpoint streams byte for byte across four
batches. During timing it checks each batch hash against the audit.

The recycling host retains two freed blocks at most, each 1 to 16 MiB, by size and alignment.
All stores use the default allocator.

The driver rotates five consumers across 40 rounds. `../follow-match/raw.csv` holds 1,200 samples.
`../follow-match/summary.csv` lists binary bytes and batch wall time, process CPU time and peak RSS.
Each median averages ranks 20 and 21. The nearest-rank p95 uses rank 38.
