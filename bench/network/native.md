# Native Zig network programs on loopback

The [runner](programs.mjs) checked 264 fresh processes at `7c616a0ae1bbe2e45312d3496bbd5ef82621b2a8`.
Each row covers 24 rotated rounds on Intel(R) Xeon(R) Processor @ 2.60GHz, Linux 6.1.190+.
Clients ran on CPU 2 and the fixture on CPU 0.

SDK rows include Zig HTTP and a fresh SQLite journal. CLI rows skip the journal.
All clients use plain HTTP. This run ranks only the clients below.

[Method and commands](README.md#native-zig-sdk) · [Raw samples](native.jsonl)

Lower medians win (bold). Wall also shows p95. Both use nearest ranks.

| Case | Client | Output B | Wall ms | p95 ms | CPU ms | Peak KiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| GET | wget | 32768 | **2.888** | 3.374 | **2.473** | **5384** |
| GET | curl | 32768 | 6.293 | 7.078 | 5.843 | 11820 |
| GET | sdk-curl | 32768 | 9.763 | 11.766 | 4.209 | 6028 |
| GET | sdk-wget | 32768 | 10.014 | 12.086 | 4.172 | 6040 |
| POST | curl | 32768 | **6.484** | 8.711 | 5.920 | 11928 |
| POST | sdk-curl | 32768 | 11.136 | 13.054 | **4.908** | **6548** |
| Git packets | wget | 430 | **2.894** | 3.814 | **2.440** | **5368** |
| Git packets | curl | 430 | 6.176 | 8.946 | 5.604 | 11812 |
| Git packets | sdk-git | 430 | 9.375 | 10.913 | 3.738 | 5912 |
| Git heads | git | 57 | **8.799** | 9.839 | 8.348 | 13164 |
| Git heads | sdk-git | 57 | 9.160 | 10.960 | **3.634** | **5916** |

## SDK wall time against the fastest external client

| Case | SDK | CLI | SDK / CLI | SDK result |
| --- | --- | --- | ---: | --- |
| GET | sdk-curl | wget | 3.38× | loss |
| GET | sdk-wget | wget | 3.47× | loss |
| POST | sdk-curl | curl | 1.72× | loss |
| Git packets | sdk-git | wget | 3.24× | loss |
| Git heads | sdk-git | git | 1.04× | loss |

## File sizes exclude shared libraries

Zig 0.17.1 ReleaseSafe, SQLite 3.46.1.
curl 8.14.1, GNU Wget 1.25.0, git version 2.55.0.

| File | Bytes |
| --- | ---: |
| `zig-out/bin/network-sdk` | 1667200 |
| `/usr/bin/curl` | 321880 |
| `/usr/bin/wget` | 482672 |
| `/opt/git/bin/git` | 4142448 |
| `/opt/git/libexec/git-core/git-remote-http` | 2363104 |
