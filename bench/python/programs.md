# Python at `7c616a0`

[Driver and raw data](README.md) · [Reproduce](../python/reproduce.md)

Each cell shows median **CPU ms / wall ms / peak RSS KiB** for the entire batch. Each median covers 7 rounds on CPU 2. Lower wins. Counts use unrounded values. Small leads can reflect noise.

| Artifact | Bytes |
| --- | ---: |
| python3 | 6,832,784 |
| nanocode-python | 73,463,864 |
| zembed-python | 638,056 |
| python-files | 1,241,064 |
| pybench | 172,736 |

## CLI

RustPython means Nanocode. N counts body iterations or input blocks for `lines` and `jsonl`. Each process starts once. `join` reads a dictionary.

| Program | N | zembed | cpython | rustpython |
| --- | ---: | ---: | ---: | ---: |
| index | 1 | 0.285 / 0.376 / 708 | 11.526 / 11.632 / 8,744 | 26.177 / 26.369 / 23,920 |
| index | 65 | 2.225 / 2.331 / 2,340 | 14.744 / 14.879 / 8,760 | 40.303 / 40.426 / 24,108 |
| index-mixed | 1 | 0.251 / 0.337 / 684 | 10.938 / 11.067 / 8,692 | 25.861 / 25.998 / 23,692 |
| index-mixed | 257 | 0.515 / 0.592 / 796 | 11.400 / 11.532 / 8,724 | 29.229 / 29.416 / 23,932 |
| join | 1 | 0.246 / 0.320 / 668 | 11.210 / 11.372 / 8,708 | 26.307 / 26.449 / 23,656 |
| join | 1025 | 0.842 / 0.914 / 852 | 11.981 / 12.105 / 8,776 | 37.411 / 37.557 / 23,836 |
| jsonl | 1 | 0.322 / 0.418 / 712 | 19.587 / 19.704 / 10,532 | 62.640 / 62.789 / 27,968 |
| jsonl | 9 | 0.677 / 0.756 / 940 | 20.449 / 20.602 / 10,492 | 68.977 / 69.162 / 28,216 |
| lines | 1 | 0.260 / 0.347 / 684 | 11.607 / 11.740 / 8,920 | 27.721 / 27.862 / 23,704 |
| lines | 33 | 0.744 / 0.881 / 780 | 14.222 / 14.385 / 8,968 | 67.925 / 68.202 / 23,616 |
| loop | 1 | 0.260 / 0.348 / 680 | 12.010 / 12.111 / 8,684 | 27.826 / 27.987 / 23,876 |
| loop | 17 | 0.380 / 0.505 / 676 | 23.248 / 23.369 / 8,752 | 54.714 / 54.853 / 23,920 |
| pin | 1 | 0.288 / 0.393 / 672 | 19.176 / 19.325 / 10,460 | 60.213 / 60.384 / 28,016 |
| pin | 257 | 0.592 / 0.684 / 860 | 19.328 / 19.473 / 10,436 | 66.784 / 66.944 / 27,936 |
| start | 1 | 0.223 / 0.302 / 680 | 11.791 / 11.895 / 8,688 | 27.007 / 27.138 / 23,680 |
| start | 4097 | 0.966 / 1.034 / 700 | 12.673 / 12.826 / 8,844 | 57.810 / 58.051 / 24,224 |
| stdin | 1 | 0.304 / 0.406 / 704 | 11.465 / 11.673 / 9,064 | 27.034 / 27.202 / 23,912 |
| stdin | 33 | 0.890 / 0.977 / 1,304 | 13.610 / 13.762 / 8,984 | 40.705 / 40.870 / 23,732 |
| sum | 1 | 0.341 / 0.434 / 680 | 12.623 / 12.765 / 8,836 | 32.075 / 32.213 / 23,740 |
| sum | 17 | 1.873 / 1.949 / 680 | 29.942 / 30.135 / 8,820 | 123.415 / 123.650 / 23,884 |

Wins / losses / ties against each reference across the rows above.

| Pair | CPU | Wall | RSS |
| --- | ---: | ---: | ---: |
| zembed vs cpython | 20 / 0 / 0 | 20 / 0 / 0 | 20 / 0 / 0 |
| zembed vs rustpython | 20 / 0 / 0 | 20 / 0 / 0 | 20 / 0 / 0 |

Median additional CPU µs per copy: paired batch minus single, divided by extra copies. Negative estimates reflect noise.

| Program | N | zembed | cpython | rustpython |
| --- | ---: | ---: | ---: | ---: |
| index | 65 | 31.359 | 50.281 | 219.688 |
| index-mixed | 257 | 0.984 | 1.008 | 13.266 |
| join | 1025 | 0.560 | 0.586 | 10.830 |
| jsonl | 9 | 42.375 | 59.125 | 850.375 |
| lines | 33 | 15.156 | 85.438 | 1257.938 |
| loop | 17 | 6.688 | 721.688 | 1688.250 |
| pin | 257 | 1.246 | -0.574 | 24.262 |
| start | 4097 | 0.181 | 0.235 | 7.519 |
| stdin | 33 | 20.344 | 70.969 | 427.219 |
| sum | 17 | 93.875 | 1111.625 | 5716.750 |

## SDK files

The SDK uses a private volume. Controls use host files. Readback matches, but storage differs.

| Program | N | zembed | cpython | rustpython |
| --- | ---: | ---: | ---: | ---: |
| append | 1 | 1.752 / 1.882 / 4,512 | 11.299 / 11.420 / 8,912 | 27.261 / 27.402 / 23,768 |
| append | 65 | 1.935 / 2.038 / 4,512 | 14.152 / 14.241 / 8,908 | 62.430 / 62.595 / 23,920 |
| summary | 1 | 1.783 / 1.895 / 4,512 | 11.980 / 12.105 / 8,920 | 38.401 / 38.562 / 25,104 |
| summary | 65 | 2.143 / 2.251 / 4,512 | 20.235 / 23.154 / 8,924 | 95.693 / 95.926 / 25,168 |
