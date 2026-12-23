# Python medians at `f2499ac`

Five [runs](python.csv) per interpreter and workload. Each row compares Zembed with the fastest interpreter whose output matched CPython's. Zembed, CPython, PyPy and MicroPython ran in one session on 23 December 2026. RustPython's samples come from the run at `e75ca42` on the same machine type, since this run had no RustPython build. It is the fastest rival only on `pidigits` and `str_concat`, which Zembed leads.

| Against | Wall time | CPU time | Peak RSS |
| :--- | ---: | ---: | ---: |
| CPython | 1.23× slower, 12 of 38 | 1.21× more, 12 of 38 | 1.24× smaller, 26 of 38 |
| PyPy | 1.41× slower, 11 of 38 | 1.40× more, 11 of 38 | 7.15× smaller, 38 of 38 |
| RustPython | 3.72× faster, 38 of 38 | 3.82× less, 38 of 38 | 5.36× smaller, 38 of 38 |
| MicroPython | 1.76× faster, 21 of 31 | 1.77× less, 21 of 31 | 2.03× smaller, 21 of 31 |

Zembed leads on 7 of 39 workloads.

| Wall time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 13.2 ms | 20.7 ms · CPython | **1.57× faster** |
| `calls_kw` | 266 ms | 35.6 ms · PyPy | 7.49× slower |
| `closures` | 113 ms | 34.2 ms · PyPy | 3.32× slower |
| `comprehensions` | 130 ms | 60.6 ms · PyPy | 2.15× slower |
| `counter` | 133 ms | 44 ms · CPython | 3.01× slower |
| `dict_int` | 218 ms | 69.6 ms · PyPy | 3.14× slower |
| `dict_ops` | 316 ms | 120 ms · PyPy | 2.63× slower |
| `dunder` | 172 ms | 58.3 ms · CPython | 2.95× slower |
| `exceptions` | 170 ms | 64.2 ms · CPython | 2.65× slower |
| `fannkuch` | 707 ms | 129 ms · PyPy | 5.47× slower |
| `fib` | 178 ms | 68.4 ms · PyPy | 2.61× slower |
| `float_nbody` | 568 ms | 64.2 ms · PyPy | 8.84× slower |
| `for_range` | 154 ms | 39 ms · PyPy | 3.96× slower |
| `fstrings` | 210 ms | 140 ms · CPython | 1.50× slower |
| `gc_cycles` | 60.4 ms | 46.9 ms · PyPy | 1.29× slower |
| `generators` | 181 ms | 66.2 ms · CPython | 2.73× slower |
| `heapq_dijkstra` | 90.5 ms | 54.2 ms · MicroPython | 1.67× slower |
| `hello` | 2.45 ms | 2.49 ms · MicroPython | **1.02× faster** |
| `inherit` | 102 ms | 40.1 ms · PyPy | 2.53× slower |
| `int_loop` | 223 ms | 33.1 ms · PyPy | 6.74× slower |
| `list_ops` | 102 ms | 66.9 ms · PyPy | 1.53× slower |
| `mandelbrot` | 422 ms | 48.6 ms · PyPy | 8.67× slower |
| `mem_dicts` | fails | 163 ms · PyPy | n/a |
| `mem_objects` | 119 ms | 67.7 ms · PyPy | 1.76× slower |
| `mem_tuples` | 240 ms | 95.8 ms · PyPy | 2.50× slower |
| `methods` | 118 ms | 46 ms · PyPy | 2.57× slower |
| `nqueens` | 24.5 ms | 19.2 ms · MicroPython | 1.28× slower |
| `pidigits` | 54.6 ms | 90.6 ms · RustPython | **1.66× faster** |
| `richards_lite` | 122 ms | 38.6 ms · PyPy | 3.17× slower |
| `set_ops` | 380 ms | 169 ms · CPython | 2.25× slower |
| `sort_ints` | 235 ms | 76.9 ms · PyPy | 3.05× slower |
| `sort_key` | 153 ms | 197 ms · CPython | **1.29× faster** |
| `spectral` | 167 ms | 70.1 ms · PyPy | 2.38× slower |
| `startup` | 2.34 ms | 2.48 ms · MicroPython | **1.06× faster** |
| `str_build` | 187 ms | 71.4 ms · CPython | 2.62× slower |
| `str_concat` | 108 ms | 2.93 s · RustPython | **27.11× faster** |
| `str_methods` | 449 ms | 217 ms · CPython | 2.07× slower |
| `tuples` | 67.9 ms | 44.4 ms · PyPy | 1.53× slower |
| `unicode` | 37.3 ms | 62.3 ms · CPython | **1.67× faster** |

Zembed leads on 7 of 39 workloads.

| CPU time | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 12.2 ms | 19.8 ms · CPython | **1.63× less** |
| `calls_kw` | 265 ms | 34.3 ms · PyPy | 7.73× more |
| `closures` | 112 ms | 33 ms · PyPy | 3.40× more |
| `comprehensions` | 129 ms | 59.4 ms · PyPy | 2.17× more |
| `counter` | 132 ms | 42.9 ms · CPython | 3.07× more |
| `dict_int` | 217 ms | 67.8 ms · PyPy | 3.20× more |
| `dict_ops` | 315 ms | 119 ms · PyPy | 2.64× more |
| `dunder` | 171 ms | 57.3 ms · CPython | 2.98× more |
| `exceptions` | 169 ms | 63 ms · CPython | 2.68× more |
| `fannkuch` | 705 ms | 128 ms · PyPy | 5.51× more |
| `fib` | 177 ms | 67 ms · PyPy | 2.65× more |
| `float_nbody` | 564 ms | 61.5 ms · PyPy | 9.17× more |
| `for_range` | 153 ms | 37.9 ms · PyPy | 4.04× more |
| `fstrings` | 209 ms | 135 ms · PyPy | 1.55× more |
| `gc_cycles` | 59.3 ms | 45.7 ms · PyPy | 1.30× more |
| `generators` | 180 ms | 65 ms · CPython | 2.77× more |
| `heapq_dijkstra` | 89.5 ms | 53.3 ms · MicroPython | 1.68× more |
| `hello` | 1.61 ms | 1.66 ms · MicroPython | **1.03× less** |
| `inherit` | 101 ms | 38.9 ms · PyPy | 2.59× more |
| `int_loop` | 222 ms | 31.9 ms · PyPy | 6.96× more |
| `list_ops` | 101 ms | 65.5 ms · PyPy | 1.54× more |
| `mandelbrot` | 420 ms | 47.3 ms · PyPy | 8.88× more |
| `mem_dicts` | fails | 161 ms · PyPy | n/a |
| `mem_objects` | 118 ms | 66.6 ms · PyPy | 1.77× more |
| `mem_tuples` | 239 ms | 93.9 ms · PyPy | 2.54× more |
| `methods` | 117 ms | 44.7 ms · PyPy | 2.62× more |
| `nqueens` | 23.6 ms | 18.3 ms · MicroPython | 1.29× more |
| `pidigits` | 53.7 ms | 89.5 ms · RustPython | **1.67× less** |
| `richards_lite` | 121 ms | 37.3 ms · PyPy | 3.25× more |
| `set_ops` | 377 ms | 168 ms · CPython | 2.25× more |
| `sort_ints` | 232 ms | 75.6 ms · PyPy | 3.06× more |
| `sort_key` | 151 ms | 195 ms · CPython | **1.29× less** |
| `spectral` | 166 ms | 68.8 ms · PyPy | 2.41× more |
| `startup` | 1.54 ms | 1.68 ms · MicroPython | **1.09× less** |
| `str_build` | 186 ms | 70.4 ms · CPython | 2.65× more |
| `str_concat` | 107 ms | 2.92 s · RustPython | **27.42× less** |
| `str_methods` | 446 ms | 216 ms · CPython | 2.07× more |
| `tuples` | 66.8 ms | 43.2 ms · PyPy | 1.55× more |
| `unicode` | 36.4 ms | 61.5 ms · CPython | **1.69× less** |

Zembed leads on 16 of 39 workloads.

| Peak RSS | Zembed | Best rival (100%) | Difference |
| :--- | ---: | ---: | ---: |
| `bigint_fact` | 10.5 MiB | 10.2 MiB · CPython | 1.03× larger |
| `calls_kw` | 10.5 MiB | 10.2 MiB · CPython | 1.03× larger |
| `closures` | 10.4 MiB | 10.8 MiB · CPython | **1.03× smaller** |
| `comprehensions` | 11 MiB | 13.7 MiB · CPython | **1.24× smaller** |
| `counter` | 27.3 MiB | 26.5 MiB · CPython | 1.03× larger |
| `dict_int` | 21.4 MiB | 36.4 MiB · CPython | **1.70× smaller** |
| `dict_ops` | 17.8 MiB | 16.8 MiB · CPython | 1.06× larger |
| `dunder` | 10.9 MiB | 10.7 MiB · CPython | 1.02× larger |
| `exceptions` | 10.8 MiB | 10.2 MiB · CPython | 1.06× larger |
| `fannkuch` | 10.6 MiB | 10.7 MiB · CPython | **1.01× smaller** |
| `fib` | 6.42 MiB | 3.83 MiB · MicroPython | 1.68× larger |
| `float_nbody` | 11.4 MiB | 10.7 MiB · CPython | 1.06× larger |
| `for_range` | 6.41 MiB | 3.77 MiB · MicroPython | 1.70× larger |
| `fstrings` | 10.7 MiB | 10.2 MiB · CPython | 1.04× larger |
| `gc_cycles` | 10.8 MiB | 10.7 MiB · CPython | 1.01× larger |
| `generators` | 6.43 MiB | 3.77 MiB · MicroPython | 1.71× larger |
| `heapq_dijkstra` | 14 MiB | 8.17 MiB · MicroPython | 1.72× larger |
| `hello` | 6.34 MiB | 3.84 MiB · MicroPython | 1.65× larger |
| `inherit` | 7.37 MiB | 3.85 MiB · MicroPython | 1.91× larger |
| `int_loop` | 6.41 MiB | 3.77 MiB · MicroPython | 1.70× larger |
| `list_ops` | 19.1 MiB | 23.3 MiB · MicroPython | **1.22× smaller** |
| `mandelbrot` | 6.58 MiB | 10.2 MiB · CPython | **1.56× smaller** |
| `mem_dicts` | fails | 60.8 MiB · MicroPython | n/a |
| `mem_objects` | 29.7 MiB | 34.4 MiB · MicroPython | **1.16× smaller** |
| `mem_tuples` | 52.1 MiB | 68.8 MiB · MicroPython | **1.32× smaller** |
| `methods` | 10.8 MiB | 10.2 MiB · CPython | 1.06× larger |
| `nqueens` | 8.92 MiB | 3.83 MiB · MicroPython | 2.33× larger |
| `pidigits` | 10.6 MiB | 11 MiB · CPython | **1.03× smaller** |
| `richards_lite` | 7.7 MiB | 10.9 MiB · CPython | **1.41× smaller** |
| `set_ops` | 33.8 MiB | 36.4 MiB · CPython | **1.08× smaller** |
| `sort_ints` | 17.7 MiB | 11.8 MiB · MicroPython | 1.50× larger |
| `sort_key` | 33.8 MiB | 33.9 MiB · CPython | **1.00× smaller** |
| `spectral` | 10.9 MiB | 10.7 MiB · CPython | 1.02× larger |
| `startup` | 6.27 MiB | 3.83 MiB · MicroPython | 1.64× larger |
| `str_build` | 41.3 MiB | 44.9 MiB · CPython | **1.09× smaller** |
| `str_concat` | 10.6 MiB | 11.7 MiB · CPython | **1.11× smaller** |
| `str_methods` | 10.8 MiB | 11.9 MiB · CPython | **1.10× smaller** |
| `tuples` | 10.4 MiB | 10.2 MiB · CPython | 1.02× larger |
| `unicode` | 11 MiB | 13.5 MiB · CPython | **1.23× smaller** |

