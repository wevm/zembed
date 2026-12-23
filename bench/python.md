# Python medians at `8659ccd`

Five [runs](python.csv) per interpreter and workload. Each row compares Zembed with the fastest interpreter whose output matched CPython's. Zembed, CPython, PyPy and MicroPython ran in one session on 23 December 2026. RustPython's samples come from the run at `e75ca42` on the same machine type, since this run had no RustPython build. It is the fastest rival only on `pidigits` and `str_concat`, which Zembed leads.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.21× slower, 12 of 39 | 1.19× more, 12 of 39 | 1.22× smaller, 26 of 39 |
| PyPy | 1.42× slower, 11 of 39 | 1.40× more, 11 of 39 | 6.92× smaller, 39 of 39 |
| RustPython | 3.65× faster, 39 of 39 | 3.75× less, 39 of 39 | 5.26× smaller, 39 of 39 |
| MicroPython | 1.70× faster, 21 of 32 | 1.70× less, 21 of 32 | 1.96× smaller, 21 of 32 |

Zembed leads on 7 of 39 workloads.

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 11 ms | 16.6 ms · CPython | **1.51× faster** |
| `calls_kw` | 268 ms | 35.7 ms · PyPy | 7.52× slower |
| `closures` | 119 ms | 36.5 ms · PyPy | 3.27× slower |
| `comprehensions` | 135 ms | 67.1 ms · PyPy | 2.01× slower |
| `counter` | 144 ms | 52.2 ms · CPython | 2.76× slower |
| `dict_int` | 242 ms | 78.1 ms · PyPy | 3.10× slower |
| `dict_ops` | 333 ms | 121 ms · PyPy | 2.76× slower |
| `dunder` | 161 ms | 56.6 ms · CPython | 2.85× slower |
| `exceptions` | 150 ms | 59 ms · CPython | 2.54× slower |
| `fannkuch` | 632 ms | 119 ms · PyPy | 5.33× slower |
| `fib` | 180 ms | 79.7 ms · CPython | 2.26× slower |
| `float_nbody` | 623 ms | 68.1 ms · PyPy | 9.16× slower |
| `for_range` | 145 ms | 38.9 ms · PyPy | 3.74× slower |
| `fstrings` | 210 ms | 136 ms · CPython | 1.55× slower |
| `gc_cycles` | 62.3 ms | 45.9 ms · PyPy | 1.36× slower |
| `generators` | 164 ms | 65 ms · CPython | 2.52× slower |
| `heapq_dijkstra` | 95.2 ms | 58 ms · MicroPython | 1.64× slower |
| `hello` | 2.39 ms | 2.49 ms · MicroPython | **1.04× faster** |
| `inherit` | 108 ms | 41.3 ms · PyPy | 2.62× slower |
| `int_loop` | 223 ms | 34.8 ms · PyPy | 6.41× slower |
| `list_ops` | 116 ms | 65.2 ms · PyPy | 1.78× slower |
| `mandelbrot` | 436 ms | 48.7 ms · PyPy | 8.95× slower |
| `mem_dicts` | 337 ms | 153 ms · PyPy | 2.20× slower |
| `mem_objects` | 137 ms | 68.5 ms · PyPy | 2.00× slower |
| `mem_tuples` | 256 ms | 103 ms · PyPy | 2.48× slower |
| `methods` | 118 ms | 47 ms · PyPy | 2.51× slower |
| `nqueens` | 23.5 ms | 17.1 ms · MicroPython | 1.38× slower |
| `pidigits` | 60.3 ms | 90.6 ms · RustPython | **1.50× faster** |
| `richards_lite` | 123 ms | 40.1 ms · PyPy | 3.08× slower |
| `set_ops` | 296 ms | 174 ms · CPython | 1.70× slower |
| `sort_ints` | 229 ms | 81 ms · PyPy | 2.82× slower |
| `sort_key` | 153 ms | 215 ms · CPython | **1.41× faster** |
| `spectral` | 156 ms | 67.4 ms · PyPy | 2.32× slower |
| `startup` | 2.3 ms | 2.4 ms · MicroPython | **1.04× faster** |
| `str_build` | 175 ms | 70 ms · CPython | 2.50× slower |
| `str_concat` | 106 ms | 2.93 s · RustPython | **27.57× faster** |
| `str_methods` | 482 ms | 180 ms · CPython | 2.68× slower |
| `tuples` | 76 ms | 44.9 ms · PyPy | 1.70× slower |
| `unicode` | 35.7 ms | 69.4 ms · CPython | **1.94× faster** |

Zembed leads on 7 of 39 workloads.

| CPU time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 10.3 ms | 15.9 ms · CPython | **1.55× less** |
| `calls_kw` | 267 ms | 34.5 ms · PyPy | 7.74× more |
| `closures` | 118 ms | 34.8 ms · PyPy | 3.40× more |
| `comprehensions` | 132 ms | 63.7 ms · PyPy | 2.08× more |
| `counter` | 143 ms | 50.9 ms · CPython | 2.81× more |
| `dict_int` | 238 ms | 75.8 ms · PyPy | 3.14× more |
| `dict_ops` | 332 ms | 119 ms · PyPy | 2.78× more |
| `dunder` | 160 ms | 55.7 ms · CPython | 2.88× more |
| `exceptions` | 149 ms | 58 ms · CPython | 2.56× more |
| `fannkuch` | 631 ms | 117 ms · PyPy | 5.38× more |
| `fib` | 179 ms | 78.6 ms · CPython | 2.28× more |
| `float_nbody` | 622 ms | 66.8 ms · PyPy | 9.31× more |
| `for_range` | 144 ms | 37.8 ms · PyPy | 3.82× more |
| `fstrings` | 209 ms | 135 ms · CPython | 1.55× more |
| `gc_cycles` | 61.3 ms | 44.6 ms · PyPy | 1.37× more |
| `generators` | 163 ms | 63.9 ms · CPython | 2.54× more |
| `heapq_dijkstra` | 94.2 ms | 57 ms · MicroPython | 1.65× more |
| `hello` | 1.62 ms | 1.69 ms · MicroPython | **1.04× less** |
| `inherit` | 106 ms | 40.1 ms · PyPy | 2.64× more |
| `int_loop` | 222 ms | 33.7 ms · PyPy | 6.58× more |
| `list_ops` | 115 ms | 63.9 ms · PyPy | 1.80× more |
| `mandelbrot` | 435 ms | 47.5 ms · PyPy | 9.16× more |
| `mem_dicts` | 336 ms | 151 ms · PyPy | 2.22× more |
| `mem_objects` | 136 ms | 65.6 ms · PyPy | 2.07× more |
| `mem_tuples` | 255 ms | 102 ms · PyPy | 2.50× more |
| `methods` | 117 ms | 44.7 ms · PyPy | 2.61× more |
| `nqueens` | 22.5 ms | 15.9 ms · MicroPython | 1.42× more |
| `pidigits` | 57.7 ms | 89.5 ms · RustPython | **1.55× less** |
| `richards_lite` | 122 ms | 38.7 ms · PyPy | 3.16× more |
| `set_ops` | 295 ms | 173 ms · CPython | 1.71× more |
| `sort_ints` | 227 ms | 79.6 ms · PyPy | 2.85× more |
| `sort_key` | 151 ms | 214 ms · CPython | **1.41× less** |
| `spectral` | 155 ms | 66 ms · PyPy | 2.36× more |
| `startup` | 1.5 ms | 1.59 ms · MicroPython | **1.06× less** |
| `str_build` | 174 ms | 68.2 ms · CPython | 2.55× more |
| `str_concat` | 105 ms | 2.92 s · RustPython | **27.80× less** |
| `str_methods` | 481 ms | 179 ms · CPython | 2.69× more |
| `tuples` | 75 ms | 43.5 ms · PyPy | 1.72× more |
| `unicode` | 34.7 ms | 68.5 ms · CPython | **1.98× less** |

Zembed leads on 15 of 39 workloads.

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 10.6 MiB | 10.2 MiB · CPython | 1.04× larger |
| `calls_kw` | 10.6 MiB | 10.2 MiB · CPython | 1.03× larger |
| `closures` | 10.5 MiB | 10.8 MiB · CPython | **1.03× smaller** |
| `comprehensions` | 11.2 MiB | 13.7 MiB · CPython | **1.22× smaller** |
| `counter` | 27.3 MiB | 26.5 MiB · CPython | 1.03× larger |
| `dict_int` | 21.5 MiB | 36.4 MiB · CPython | **1.69× smaller** |
| `dict_ops` | 18 MiB | 16.8 MiB · CPython | 1.07× larger |
| `dunder` | 11 MiB | 10.7 MiB · CPython | 1.02× larger |
| `exceptions` | 10.9 MiB | 10.2 MiB · CPython | 1.07× larger |
| `fannkuch` | 10.7 MiB | 10.7 MiB · CPython | 1.00× larger |
| `fib` | 6.5 MiB | 3.84 MiB · MicroPython | 1.69× larger |
| `float_nbody` | 11.4 MiB | 10.7 MiB · CPython | 1.06× larger |
| `for_range` | 6.49 MiB | 3.83 MiB · MicroPython | 1.69× larger |
| `fstrings` | 10.8 MiB | 10.2 MiB · CPython | 1.06× larger |
| `gc_cycles` | 10.9 MiB | 10.7 MiB · CPython | 1.02× larger |
| `generators` | 6.51 MiB | 3.83 MiB · MicroPython | 1.70× larger |
| `heapq_dijkstra` | 14.2 MiB | 8.16 MiB · MicroPython | 1.75× larger |
| `hello` | 6.42 MiB | 3.83 MiB · MicroPython | 1.68× larger |
| `inherit` | 7.45 MiB | 3.73 MiB · MicroPython | 2.00× larger |
| `int_loop` | 6.49 MiB | 3.78 MiB · MicroPython | 1.72× larger |
| `list_ops` | 19.3 MiB | 23.3 MiB · MicroPython | **1.21× smaller** |
| `mandelbrot` | 6.66 MiB | 10.2 MiB · CPython | **1.53× smaller** |
| `mem_dicts` | 64.8 MiB | 60.7 MiB · MicroPython | 1.07× larger |
| `mem_objects` | 29.8 MiB | 34.3 MiB · MicroPython | **1.15× smaller** |
| `mem_tuples` | 52.2 MiB | 68.8 MiB · MicroPython | **1.32× smaller** |
| `methods` | 10.9 MiB | 10.2 MiB · CPython | 1.06× larger |
| `nqueens` | 9.12 MiB | 3.79 MiB · MicroPython | 2.41× larger |
| `pidigits` | 10.7 MiB | 11 MiB · CPython | **1.02× smaller** |
| `richards_lite` | 7.71 MiB | 10.9 MiB · CPython | **1.41× smaller** |
| `set_ops` | 34 MiB | 36.3 MiB · CPython | **1.07× smaller** |
| `sort_ints` | 17.9 MiB | 11.8 MiB · MicroPython | 1.52× larger |
| `sort_key` | 33.7 MiB | 33.9 MiB · CPython | **1.00× smaller** |
| `spectral` | 11 MiB | 10.7 MiB · CPython | 1.03× larger |
| `startup` | 6.35 MiB | 3.87 MiB · MicroPython | 1.64× larger |
| `str_build` | 41.3 MiB | 44.7 MiB · CPython | **1.08× smaller** |
| `str_concat` | 10.8 MiB | 11.8 MiB · CPython | **1.09× smaller** |
| `str_methods` | 10.9 MiB | 12 MiB · CPython | **1.10× smaller** |
| `tuples` | 10.5 MiB | 10.2 MiB · CPython | 1.03× larger |
| `unicode` | 11 MiB | 13.5 MiB · CPython | **1.22× smaller** |

