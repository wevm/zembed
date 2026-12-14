# Network programs on loopback

The [runner](programs.mjs) checked 264 fresh processes at `7c616a0ae1bbe2e45312d3496bbd5ef82621b2a8`.
Each row covers 24 rotated rounds on Intel(R) Xeon(R) Processor @ 2.60GHz, Linux 6.1.190+.
Clients ran on CPU 2 and the fixture on CPU 0.

[Method and commands](README.md#network-programs) · [Raw samples](programs.jsonl)

Lower medians win (bold). Wall also shows p95. Both use nearest ranks.

| Case | Client | Output B | Wall ms | p95 ms | CPU ms | Peak KiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GET | wget | 32768 | **3.179** | 4.064 | **2.713** | **5388** |
| GET | curl | 32768 | 7.095 | 8.048 | 6.680 | 11836 |
| GET | sdk-wget | 32768 | 92.529 | 98.932 | 85.899 | 66576 |
| GET | sdk-curl | 32768 | 93.682 | 108.062 | 86.296 | 66568 |
| POST | curl | 32768 | **6.928** | 8.924 | **6.412** | **11932** |
| POST | sdk-curl | 32768 | 101.915 | 119.227 | 95.382 | 72312 |
| Git packets | wget | 430 | **3.109** | 4.787 | **2.620** | **5380** |
| Git packets | curl | 430 | 7.044 | 8.567 | 6.445 | 11792 |
| Git packets | sdk-git | 430 | 90.962 | 104.675 | 85.243 | 66112 |
| Git heads | git | 57 | **9.649** | 12.621 | **9.104** | **13164** |
| Git heads | sdk-git | 57 | 93.053 | 106.792 | 86.885 | 66136 |

## SDK wall time against the fastest external client

| Case | SDK | CLI | SDK / CLI | SDK result |
| --- | --- | --- | ---: | --- |
| GET | sdk-wget | wget | 29.11× | loss |
| GET | sdk-curl | wget | 29.47× | loss |
| POST | sdk-curl | curl | 14.71× | loss |
| Git packets | sdk-git | wget | 29.26× | loss |
| Git heads | sdk-git | git | 9.64× | loss |

## File sizes exclude shared libraries

Node v26.13.1, Bun 1.4.4, Zig 0.17.1, wasm-opt version 133 (version_133).
curl 8.14.1, GNU Wget 1.25.0, git version 2.55.0.

| File | Bytes |
| --- | ---: |
| `/usr/local/bin/node` | 150348872 |
| `zig-out/bin/program.mjs` | 141458 |
| `zig-out/bin/zembed-net.wasm` | 63812 |
| `zig-out/bin/zembed-jobs.wasm` | 275214 |
| `/usr/bin/curl` | 321880 |
| `/usr/bin/wget` | 482672 |
| `/opt/git/bin/git` | 4142448 |
| `/opt/git/libexec/git-core/git-remote-http` | 2363104 |
