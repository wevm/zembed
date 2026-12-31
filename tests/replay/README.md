# Recordings of the Zig engine

Each file holds what the Zig engine of release v0.46.1 (`397ee941`) did with a series of cells: every
operation, then its state, report, fuel, heap top, collections and snapshot hash.
`conform --replay` repeats the operations on the Blood engine and compares each result, so a check
needs no Zig.

| File | Program and arguments | Holds | Bytes | SHA-256 of the recording |
| --- | --- | --- | --- | --- |
| `sim.xz` | `record-sim 0 40` | 40 seeds of `tests/sim/zembed.zig`: generated programs, and cases of `tests/js` on odd seeds | 10,465,677 | `ddb1a1bebd8a85c1181b8f8a003c38216baeae0dc2609de36d93633c3c2d4727` |
| `forge.xz` | `record-forge 0 100` | 100 seeds of forged snapshots | 2,652,685 | `cde664f4c276337e9c7d6a612062597be4343805c8ba8a707191739f09cbaca4` |
| `syntax.xz` | `record-syntax 0 1000` | 1,000 seeds of token sequences, as JavaScript and as TypeScript | 903,451 | `f070c3e7b5630120869cd071eb5d3e4723183840bad09b34752e3f0d5016c3a0` |
| `thaw.xz` | `record-thaw` | the corpus of `tests/thaw_fuzz.zig` | 123,621 | `5cd081d31e0054406b632529e5408f32e662495f0bcc7b95f40634eea8e40ada` |
| `types.xz` | `record-types` | the corpus of `tests/typescript.zig` | 5,011 | `fcc1f795ec460e216ab165e9e5f83bd07f467122685fe5123a5632f9db3bf8eb` |

`tools/reference/record.zig` defines the format. `record-forge` skips a forged snapshot that stops the
Zig engine on an assertion.

Each cell keeps the clock it opened at, and some cells of the simulation draw a seed from the system.
A recording holds both, so the replay repeats them, and two recordings of one seed differ there and in
the snapshot hashes that cover them.

## Replay

```sh
# Build the replayer, then run each recording. A difference names its cell and exits with 1.
blood/tools/images.sh realm esnext
(cd blood && blood build apps/conform --release -o /tmp/conform)
for file in tests/replay/*.xz; do xz -dc "$file" | /tmp/conform --replay || echo "$file differs"; done
```

## Record

```sh
# Build the frozen engine outside the checkout, then record more seeds than the files hold.
bin=$(tools/reference.sh recorders)
"$bin/record-sim" 0 400 3>&1 >/dev/null | /tmp/conform --replay
"$bin/record-forge" 0 3000 3>&1 >/dev/null | /tmp/conform --replay
"$bin/record-syntax" 0 20000 3>&1 >/dev/null | /tmp/conform --replay
```

`record-sim` reads the cases of `tests/js` for its odd seeds, so it runs from the root of a checkout
whose cases equal the release's.

A recording is a second opinion, not a specification. The first intended change to the fuel, the
spec version or the heap's layout retires the files it reaches. That change records the next ones from
the Blood engine, under review.
