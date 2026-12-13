# Code Mode benchmarks

| Lowest median across 29 scripts | zembed `4cc3a59` | djs `21eda41a` | QuickJS `1febd3c` |
| :--- | ---: | ---: | ---: |
| CPU time | **26** | 0 | 3 |
| Elapsed time | **26** | 0 | 3 |
| Peak resident memory | **27** | 0 | 2 |

Medians of nine runs per case on one Linux x86-64 CPU. All 783 script results matched the expected output.

[All medians](results.md) · [Heap limits at `4cc3a59`](heaps.md) · [Method and builds](METHOD.md) · [Raw samples](samples.csv)

## CPU time per script

| Process CPU (ms) | zembed | djs | QuickJS |
| :--- | ---: | ---: | ---: |
| Start and print 1 | **0.397** | 1.477 | 1.400 |
| 3 million loop iterations | **39.109** | 184.612 | 86.271 |
| 40,000 JSON rows | **19.996** | 36.382 | 65.288 |
| 50,000 promise waits | **6.067** | 11.649 | 21.581 |
| Sort 100,000 objects | **136.993** | 342.701 | 196.039 |
| Search a log line 1,000 times | **4.620** | 21.464 | 131.779 |
| Insert 100,000 map entries, keep 1,000 | 13.085 | 32.883 | **12.946** |
| Rotate 160 batches of 5,000 objects | 165.538 | 232.218 | **157.630** |
| Cycle through 64 buffers | 82.382 | 115.587 | **58.276** |

## QuickJS uses less memory when buffers and objects rotate

| Peak RSS (MiB) | zembed | djs | QuickJS |
| :--- | ---: | ---: | ---: |
| Start and print 1 | **2.11** | 4.95 | 3.92 |
| Sort 100,000 objects | **23.40** | 28.11 | 24.83 |
| Rotate 160 batches of 5,000 objects | 18.73 | 9.66 | **7.44** |
| Touch one 16 MiB buffer | **18.27** | 21.29 | 19.74 |
| Cycle through 64 buffers of 1 to 8 MiB | 62.59 | 26.44 | **21.93** |

![Resident memory over elapsed milliseconds for each engine during object and buffer rotation](streams.png)

Each line tracks one separate run. Dots mark the last sample before exit. [Trace data](trace.csv)

## Long sessions on zembed

| Work in one process | Cells | Total CPU (ms) | Peak RSS (MiB) |
| :--- | ---: | ---: | ---: |
| 50,000 increments of one stored counter | 50,000 | 446.580 | 2.30 |
| 10 million labeled objects | 1,000 | 1,315.638 | 3.62 |
| 128,000 sequential tool calls | 1,000 | 333.679 | 2.38 |

![Cumulative CPU seconds and current RSS over elapsed seconds in three zembed sessions](sessions.png)

The djs and QuickJS file commands start a new process per script. Only zembed runs the persistent cell protocol here. [Long-session samples](soak.csv)

## All 13 standard sessions on zembed

| Session | Cells | Work per cell | Total CPU (ms) | Peak RSS (MiB) |
| :--- | ---: | :--- | ---: | ---: |
| Cold | 1 | Store 42 | 0.333 | 2.16 |
| Warm | 100 | Store 42 | 1.177 | 2.30 |
| Numeric | 1 | Sum 500,000 integers | 0.609 | 2.16 |
| Loops | 20 | Sum 500,000 integers | 5.942 | 2.30 |
| Heap | 1 | Build and read 10,000 objects | 2.012 | 3.48 |
| Objects | 20 | Build and read 10,000 objects | 28.969 | 3.61 |
| Sequential | 1 | Await 128 echoes | 0.760 | 2.25 |
| Tools | 20 | Await 128 echoes | 7.690 | 2.39 |
| Parallel | 1 | Settle 64 calls in reverse | 0.831 | 2.30 |
| Yield | 1 | Emit text before and after yield | 0.306 | 2.18 |
| Store | 100 | Increment one counter | 1.371 | 2.30 |
| Store-long | 1,000 | Increment one counter | 9.700 | 2.30 |
| Journal | 2 | Record 128 answers, then replay | 1.613 | 2.38 |
